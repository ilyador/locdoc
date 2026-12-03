use super::*;
use yrs::GetString;

fn check(replica: &Replica, expected: &str) {
    assert_eq!(replica.source, expected);
    assert_eq!(replica.text.get_string(&replica.doc.transact()), expected);
}

#[test]
fn yjs_v1_cursor_survives_insert_and_restart() {
    // Yjs 13.6.33: client 7 inserts A🍊B into content, cursor before B.
    let wire = [
        1, 1, 7, 0, 4, 1, 7, 99, 111, 110, 116, 101, 110, 116, 6, 65, 240, 159, 141, 138, 66, 0,
    ];
    let cursor = br#"{"type":null,"tname":"content","item":{"client":7,"clock":3},"assoc":0}"#;
    let mut a = Replica::new();
    a.apply(&wire).unwrap();
    assert_eq!(a.resolve(cursor), Some(3));
    let left = a.position(3, true).unwrap();
    a.edit(3, 0, "אב").unwrap();
    let mut b = Replica::new();
    b.apply(&a.snapshot()).unwrap();
    check(&b, "A🍊אבB");
    assert_eq!(b.resolve(cursor), Some(5));
    assert_eq!(b.resolve(&left), Some(3));
}

#[test]
fn invalid_ranges_and_frames_leave_source_unchanged() {
    let mut a = Replica::new();
    a.edit(0, 0, "🍊").unwrap();
    assert!(a.edit(0, 1, "").is_none());
    assert!(a.edit(1, 0, "bad").is_none());
    assert!(a.edit(2, u32::MAX, "").is_none());
    assert!(a.edit(2, 0, "\r").is_none());
    assert!(a.apply(&[1]).is_none());
    assert!(
        a.resolve(br#"{"item":{"client":9007199254740992,"clock":0}}"#)
            .is_none()
    );
    a.edit(2, 0, "!").unwrap();
    check(&a, "🍊!");
}

#[test]
fn concurrent_offline_edits_merge_after_restart_and_duplicate_delivery() {
    let mut phone = Replica::new();
    let mut desktop = Replica::new();
    let base = phone.edit(0, 0, "hello world!").unwrap();
    desktop.apply(&base).unwrap();
    let queued = phone.edit(0, 5, "שלום").unwrap();
    desktop.edit(6, 5, "🍊").unwrap();
    desktop.edit(8, 1, "?").unwrap();
    let mut resumed = Replica::new();
    resumed.apply(&base).unwrap();
    resumed.apply(&queued).unwrap();
    let to_phone = desktop
        .diff(&resumed.doc.transact().state_vector().encode_v1())
        .unwrap();
    let to_desktop = resumed
        .diff(&desktop.doc.transact().state_vector().encode_v1())
        .unwrap();
    resumed.apply(&to_phone).unwrap();
    desktop.apply(&to_desktop).unwrap();
    assert!(desktop.apply(&queued).unwrap().is_empty());
    assert!(resumed.apply(&to_phone).unwrap().is_empty());
    check(&desktop, "שלום 🍊?");
    check(&resumed, "שלום 🍊?");
}

#[test]
fn snapshot_preserves_out_of_order_updates() {
    let mut a = Replica::new();
    let first = a.edit(0, 0, "first").unwrap();
    let second = a.edit(5, 0, " second").unwrap();
    let mut b = Replica::new();
    assert!(b.apply(&second).unwrap().is_empty());
    let mut c = Replica::new();
    c.apply(&b.snapshot()).unwrap();
    c.apply(&first).unwrap();
    check(&c, "first second");
}

#[test]
fn large_source_uses_small_local_updates_and_disjoint_remote_ranges() {
    let mut a = Replica::new();
    let mut b = Replica::new();
    b.apply(&a.edit(0, 0, &"a".repeat(1_000_000)).unwrap())
        .unwrap();
    assert!(a.edit(0, 1, "🍊").unwrap().len() < 128);
    assert!(a.edit(1_000_000, 1, "z").unwrap().len() < 128);
    let diff = a
        .diff(&b.doc.transact().state_vector().encode_v1())
        .unwrap();
    assert_eq!(
        b.apply(&diff).unwrap(),
        [
            Edit {
                start: 0,
                length: 1,
                text: "🍊".into()
            },
            Edit {
                start: 1_000_000,
                length: 1,
                text: "z".into()
            },
        ]
    );
    check(&b, &a.source.to_string());
}

#[test]
fn batch_preflights_each_intermediate_range_and_preserves_untouched_ids() {
    let mut a = Replica::new();
    let mut b = Replica::new();
    let source = "🍊[[comment(A): note]]";
    b.apply(&a.edit(0, 0, source).unwrap()).unwrap();
    let marker = b.position(2, false).unwrap();
    let before = a.snapshot();
    assert!(
        a.edit_many(&[(0, 0, "**".into()), (3, 1, "".into())])
            .is_none()
    );
    assert_eq!(a.snapshot(), before);
    check(&a, source);
    let update = a
        .edit_many(&[(0, 0, "**".into()), (4, 0, "**".into())])
        .unwrap();
    b.apply(&update).unwrap();
    check(&b, "**🍊**[[comment(A): note]]");
    assert_eq!(b.resolve(&marker), Some(6));
    assert_eq!(b.position(6, false), Some(marker));
}

#[test]
fn local_history_preserves_peer_insertions_and_record_identity() {
    let mut peer = Replica::new();
    let mut phone = Replica::new();
    let record = "[[comment(Sam): yes]]";
    phone
        .apply(&peer.edit(0, 0, &format!("ab{record}")).unwrap())
        .unwrap();
    let anchor = peer.position(2, false).unwrap();
    // One formatting transaction, then a peer inserts inside it.
    peer.apply(
        &phone
            .edit_many(&[(2, 0, "**".into()), (0, 0, "**".into())])
            .unwrap(),
    )
    .unwrap();
    phone.apply(&peer.edit(3, 0, "🍊").unwrap()).unwrap();
    let (undo, patches) = phone.navigate(false, false, false).unwrap();
    assert_eq!(patches.len(), 2);
    peer.apply(&undo).unwrap();
    for r in [&phone, &peer] {
        check(r, &format!("a🍊b{record}"));
        assert_eq!(r.resolve(&anchor), Some(4));
    }
    assert!(!phone.history.as_ref().unwrap().can_undo());
    let (redo, _) = phone.navigate(true, false, false).unwrap();
    peer.apply(&redo).unwrap();
    for r in [&phone, &peer] {
        check(r, &format!("**a🍊b**{record}"));
        assert_eq!(r.resolve(&anchor), Some(8));
    }
}

#[test]
fn undo_does_not_publish_an_empty_revision_after_peer_deletion() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    peer.apply(&phone.edit(0, 0, "gone").unwrap()).unwrap();
    phone.apply(&peer.edit(0, 4, "").unwrap()).unwrap();
    let (update, edits) = phone.navigate(false, false, false).unwrap();
    assert!(update.is_empty() && edits.is_empty());
    assert!(!phone.history.as_ref().unwrap().can_undo());
}

fn history_stacks(
    replica: &Replica,
) -> (Vec<yrs::undo::StackItem<()>>, Vec<yrs::undo::StackItem<()>>) {
    let history = replica.history.as_ref().unwrap();
    (history.undo_stack().to_vec(), history.redo_stack().to_vec())
}

#[test]
fn refused_undo_preserves_both_stacks_and_follows_restored_items_on_retry() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    let record = "[[comment(Sam): hello]]";
    phone.apply(&peer.edit(0, 0, "🍊\\").unwrap()).unwrap();
    peer.apply(&phone.edit(0, 0, "A").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    // A single disjoint edit around a peer's surrogate pair.
    peer.apply(
        &phone
            .edit_many(&[(4, 0, "X".into()), (0, 0, "[".into())])
            .unwrap(),
    )
    .unwrap();
    phone.history.as_mut().unwrap().reset();
    // The peer will erase this group entirely. A refused command must
    // not pop even the skipped entry above the effective undo target.
    peer.apply(&phone.edit(6, 0, "z").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(5, 1, "").unwrap()).unwrap();
    // X is now a restored item. The older insertion still references
    // its original ID and must follow the live redone link on retry.
    peer.apply(&phone.navigate(false, true, false).unwrap().0)
        .unwrap();
    phone.apply(&peer.edit(6, 1, record).unwrap()).unwrap();
    let marker = phone.position(6, false).unwrap();
    let restored = phone.position(5, false).unwrap();
    let before = phone.snapshot();
    let stacks = history_stacks(&phone);
    assert_eq!((stacks.0.len(), stacks.1.len()), (3, 1));
    for _ in 0..2 {
        assert!(phone.navigate(false, true, false).is_none());
        assert!(matches!(phone.refusal, Some(Refusal::Conversation)));
        assert_eq!(history_stacks(&phone), stacks);
        assert_eq!(phone.snapshot(), before);
        assert_eq!(phone.position(5, false), Some(restored.clone()));
        assert_eq!(phone.position(6, false), Some(marker.clone()));
        check(&phone, &format!("[A🍊\\X{record}"));
    }

    // The peer removes the backslash that would have escaped the record.
    phone.apply(&peer.edit(4, 1, "").unwrap()).unwrap();
    for (redo, prefix) in [
        (false, "A🍊"),
        (false, "🍊"),
        (true, "A🍊"),
        (true, "[A🍊X"),
        (true, "[A🍊"),
    ] {
        let (update, _) = phone.navigate(redo, true, false).unwrap();
        peer.apply(&update).unwrap();
        for r in [&phone, &peer] {
            check(r, &format!("{prefix}{record}"));
            assert_eq!(
                r.position(prefix.encode_utf16().count() as u32, false),
                Some(marker.clone())
            );
        }
    }
}

#[test]
fn refused_redo_keeps_older_undo_and_later_redo_until_peer_withdraws_thread() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    let record = "[[comment(Sam): hello]]";
    phone.apply(&peer.edit(0, 0, "Text").unwrap()).unwrap();
    peer.apply(&phone.edit(4, 0, "🍊").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(0, 0, "```\n").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(10, 0, "!").unwrap()).unwrap();
    for _ in 0..2 {
        peer.apply(&phone.navigate(false, false, false).unwrap().0)
            .unwrap();
    }
    phone.apply(&peer.edit(6, 0, record).unwrap()).unwrap();
    let before = phone.snapshot();
    let stacks = history_stacks(&phone);
    assert_eq!((stacks.0.len(), stacks.1.len()), (1, 2));
    assert!(phone.navigate(true, false, false).is_none());
    assert!(matches!(phone.refusal, Some(Refusal::Conversation)));
    assert_eq!(history_stacks(&phone), stacks);
    assert_eq!(phone.snapshot(), before);
    check(&phone, &format!("Text🍊{record}"));

    // The peer withdraws the record and edits inside the retained text.
    phone
        .apply(&peer.edit(6, record.len() as u32, "").unwrap())
        .unwrap();
    phone.apply(&peer.edit(1, 0, "é").unwrap()).unwrap();
    for (redo, expected) in [
        (true, "```\nTéext🍊"),
        (true, "```\nTéext🍊!"),
        (false, "```\nTéext🍊"),
        (false, "Téext🍊"),
        (false, "Téext"),
    ] {
        peer.apply(&phone.navigate(redo, false, false).unwrap().0)
            .unwrap();
        check(&phone, expected);
        check(&peer, expected);
    }
}

#[test]
fn undo_follows_every_restored_piece_around_peer_insertion() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    peer.apply(&phone.edit(0, 0, "a🍊c").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(0, 4, "").unwrap()).unwrap();
    peer.apply(&phone.navigate(false, false, false).unwrap().0)
        .unwrap();
    phone.apply(&peer.edit(1, 0, "X").unwrap()).unwrap();
    let x = peer.position(1, false).unwrap();
    for (redo, expected, offset) in [(false, "X", 0), (true, "aX🍊c", 1), (false, "X", 0)] {
        peer.apply(&phone.navigate(redo, false, false).unwrap().0)
            .unwrap();
        for replica in [&phone, &peer] {
            check(replica, expected);
            assert_eq!(replica.position(offset, false), Some(x.clone()));
        }
    }
}

#[test]
fn undo_follows_restored_suffix_after_peer_deletes_first_piece() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    peer.apply(&phone.edit(0, 0, "abc").unwrap()).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(0, 3, "").unwrap()).unwrap();
    peer.apply(&phone.navigate(false, false, false).unwrap().0)
        .unwrap();
    phone.apply(&peer.edit(0, 1, "").unwrap()).unwrap();
    for (redo, expected) in [(false, ""), (true, "bc")] {
        let (update, _) = phone.navigate(redo, false, false).unwrap();
        assert!(!update.is_empty());
        peer.apply(&update).unwrap();
        check(&phone, expected);
        check(&peer, expected);
    }
}

#[test]
fn valid_history_keeps_redone_links_across_multiple_steps() {
    let mut phone = Replica::new();
    let mut peer = Replica::new();
    let record = "[[comment(Sam): hello]]";
    phone.apply(&peer.edit(0, 0, record).unwrap()).unwrap();
    phone.edit(0, 0, "abc").unwrap();
    phone.history.as_mut().unwrap().reset();
    phone.edit(1, 1, "").unwrap();
    for (redo, prefix) in [(false, "abc"), (false, ""), (true, "abc"), (true, "ac")] {
        phone.navigate(redo, true, false).unwrap();
        check(&phone, &format!("{prefix}{record}"));
    }
}

#[test]
fn size_limit_counts_utf8_checks_the_final_batch_and_allows_recovery() {
    let mut phone = Replica::new();
    phone.edit(0, 0, &"a".repeat(MAX_BYTES - 3)).unwrap();
    assert!(phone.edit(0, 0, "🍊").is_none());
    assert!(matches!(phone.refusal, Some(Refusal::Size)));
    assert!(
        phone
            .edit_many(&[(0, 0, "🍊".into()), (0, 0, "!".into())])
            .is_none()
    );
    assert_eq!(phone.source.len_bytes(), MAX_BYTES - 3);
    phone
        .edit_many(&[(0, 0, "🍊".into()), (2, 1, "".into())])
        .unwrap();
    assert_eq!(phone.source.len_bytes(), MAX_BYTES);
    // A peer may bring a previously oversized draft across the boundary.
    let mut peer = Replica::new();
    peer.apply(&phone.snapshot()).unwrap();
    peer.source.insert(0, "extra");
    phone.apply(&peer.commit([(0, 0, "extra")])).unwrap();
    phone.history.as_mut().unwrap().reset();
    peer.apply(&phone.edit(0, 1, "").unwrap()).unwrap();
    let stacks = history_stacks(&phone);
    assert!(phone.navigate(false, true, false).is_none());
    assert!(matches!(phone.refusal, Some(Refusal::HistorySize)));
    assert_eq!(history_stacks(&phone), stacks);
    assert_eq!(phone.source.len_bytes(), MAX_BYTES + 4);
    let tail = peer.source.len_utf16_cu() as u32 - 5;
    phone.apply(&peer.edit(tail, 5, "").unwrap()).unwrap();
    peer.apply(&phone.navigate(false, true, false).unwrap().0)
        .unwrap();
    assert_eq!(phone.source.len_bytes(), MAX_BYTES);
    assert_eq!(peer.source, phone.source);
}
