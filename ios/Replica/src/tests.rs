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
    let (undo, patches) = phone.navigate(false).unwrap();
    assert_eq!(patches.len(), 2);
    peer.apply(&undo).unwrap();
    for r in [&phone, &peer] {
        check(r, &format!("a🍊b{record}"));
        assert_eq!(r.resolve(&anchor), Some(4));
    }
    assert!(!phone.history.as_ref().unwrap().can_undo());
    let (redo, _) = phone.navigate(true).unwrap();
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
    let (update, edits) = phone.navigate(false).unwrap();
    assert!(update.is_empty() && edits.is_empty());
    assert!(!phone.history.as_ref().unwrap().can_undo());
}
