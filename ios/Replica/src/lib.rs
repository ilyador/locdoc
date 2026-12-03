//! The same wire codec and CRDT as the server. Local writes encode only their
//! transaction. Remote writes report Yrs deltas, preserving untouched text.
use ropey::Rope;
use std::cell::RefCell;
use std::rc::Rc;
use yrs::{
    Any, Assoc, Doc, IndexedSequence, Observable, OffsetKind, Options, Out, ReadTxn, StateVector,
    StickyIndex, Text, TextRef, Transact, Update,
    types::Delta,
    updates::{decoder::Decode, encoder::Encode},
};

mod ffi;
mod records;
use ffi::{Bytes, input};

const MAX_BYTES: usize = 5_000_000;

#[derive(Clone, Copy)]
enum Refusal {
    Size,
    HistorySize,
    Conversation,
}

struct Replica {
    doc: Doc,
    text: TextRef,
    // Indexed UTF-16 boundaries let us reject partial surrogate deletions before
    // mutating Yrs, without walking the document for every keystroke.
    source: Rope,
    history: Option<yrs::undo::UndoManager<()>>,
    valid: bool,
    refusal: Option<Refusal>,
}

#[derive(Debug, Default, PartialEq)]
struct Edit {
    start: u32,
    length: u32,
    text: String,
}

fn changes(delta: &[Delta]) -> Option<Vec<Edit>> {
    let mut edits = Vec::new();
    let mut change = Edit::default();
    for op in delta {
        match op {
            Delta::Retain(count, _) => {
                let next = change.start + change.text.encode_utf16().count() as u32 + count;
                if change.length != 0 || !change.text.is_empty() {
                    edits.push(change);
                }
                change = Edit {
                    start: next,
                    ..Default::default()
                };
            }
            Delta::Deleted(count) => change.length += count,
            Delta::Inserted(Out::Any(Any::String(s)), _) => change.text.push_str(s),
            Delta::Inserted(..) => return None,
        }
    }
    if change.length != 0 || !change.text.is_empty() {
        edits.push(change);
    }
    Some(edits)
}

impl Replica {
    fn new() -> Self {
        let doc = Doc::with_options(Options {
            offset_kind: OffsetKind::Utf16,
            ..Options::default()
        });
        let text = doc.get_or_insert_text("content");
        Self {
            doc,
            text,
            source: Rope::new(),
            history: None,
            valid: true,
            refusal: None,
        }
    }

    fn boundary(source: &Rope, offset: u32) -> Option<usize> {
        let unit = offset as usize;
        let index = source.try_utf16_cu_to_char(unit).ok()?;
        (source.char_to_utf16_cu(index) == unit).then_some(index)
    }

    fn splice(source: &mut Rope, start: u32, length: u32, value: &str) -> Option<()> {
        if value.contains('\r') {
            return None;
        }
        let range =
            Self::boundary(source, start)?..Self::boundary(source, start.checked_add(length)?)?;
        source.remove(range.clone());
        source.insert(range.start, value);
        Some(())
    }

    fn edit(&mut self, start: u32, length: u32, value: &str) -> Option<Vec<u8>> {
        self.valid.then_some(())?;
        self.refusal = None;
        let before = self.source.clone();
        Self::splice(&mut self.source, start, length, value)?;
        self.check_size(before)?;
        Some(self.commit([(start, length, value)]))
    }

    fn edit_many(&mut self, edits: &[(u32, u32, String)]) -> Option<Vec<u8>> {
        (self.valid && !edits.is_empty()).then_some(())?;
        self.refusal = None;
        // Rope clones share untouched chunks. Validate the entire sequence
        // against its intermediate text before assigning any CRDT clocks.
        let before = self.source.clone();
        for (start, length, value) in edits {
            if Self::splice(&mut self.source, *start, *length, value).is_none() {
                self.source = before;
                return None;
            }
        }
        self.check_size(before)?;
        Some(self.commit(edits.iter().map(|(s, n, value)| (*s, *n, value.as_str()))))
    }

    fn check_size(&mut self, before: Rope) -> Option<()> {
        if self.source.len_bytes() > MAX_BYTES && self.source.len_bytes() >= before.len_bytes() {
            self.source = before;
            self.refusal = Some(Refusal::Size);
            return None;
        }
        Some(())
    }

    fn commit<'a>(&mut self, edits: impl IntoIterator<Item = (u32, u32, &'a str)>) -> Vec<u8> {
        // After an unexpected integration failure the caller must replay the
        // durable journal. Never export partially mutated state.
        self.valid = false;
        // Install capture only on the first local write. Replayed journal
        // updates and peer transactions never carry this origin.
        self.history.get_or_insert_with(|| {
            let start = std::time::Instant::now();
            let mut history = yrs::undo::UndoManager::with_options(yrs::undo::Options {
                timestamp: std::sync::Arc::new(move || 1 + start.elapsed().as_millis() as u64),
                ..Default::default()
            });
            history.expand_scope(&self.doc, &self.text);
            history.include_origin("editor");
            history
        });
        let mut txn = self.doc.transact_mut_with("editor");
        for (start, length, value) in edits {
            if length > 0 {
                self.text.remove_range(&mut txn, start, length);
            }
            if !value.is_empty() {
                self.text.insert(&mut txn, start, value);
            }
        }
        let update = txn.encode_update_v1();
        drop(txn);
        self.valid = true;
        update
    }

    fn apply(&mut self, bytes: &[u8]) -> Option<Vec<Edit>> {
        self.valid.then_some(())?;
        let update = Update::decode_v1(bytes).ok()?;
        self.observe_changes(|r| r.doc.transact_mut().apply_update(update).ok())
    }

    // An undo is a new local Yrs transaction. Publish only that transaction,
    // including its delete set, and use the same disjoint patches as peers.
    fn navigate(&mut self, redo: bool, plain: bool, both: bool) -> Option<(Vec<u8>, Vec<Edit>)> {
        self.valid.then_some(())?;
        self.refusal = None;
        // Validate the exact live history targets before Yrs allocates clocks
        // or pops a stack. Snapshots omit the links used by later redo steps.
        let mut predicted = None;
        let mut refused = false;
        let update = Rc::new(RefCell::new(Vec::new()));
        let sink = update.clone();
        self.doc
            .observe_update_v1("history", move |_, event| {
                *sink.borrow_mut() = event.update.clone();
            })
            .ok()?;
        let edits = self.observe_changes(|r| {
            if let Some(history) = &mut r.history {
                refused = history
                    .navigate_text_if(redo, |delta| {
                        let Some(edits) = changes(delta) else {
                            return false;
                        };
                        let mut next = r.source.clone();
                        for edit in &edits {
                            if Self::splice(&mut next, edit.start, edit.length, &edit.text)
                                .is_none()
                            {
                                return false;
                            }
                        }
                        if next.len_bytes() > MAX_BYTES
                            && next.len_bytes() >= r.source.len_bytes()
                            && !edits.is_empty()
                        {
                            r.refusal = Some(Refusal::HistorySize);
                            return false;
                        }
                        if !records::preserved(&r.source, &next, &edits, plain)
                            || (both && !records::preserved(&r.source, &next, &edits, !plain))
                        {
                            r.refusal = Some(Refusal::Conversation);
                            return false;
                        }
                        predicted = Some(next);
                        true
                    })
                    .is_none();
            }
            Some(())
        });
        self.doc.unobserve_update_v1("history").ok()?;
        let edits = edits?;
        if refused {
            return None;
        }
        debug_assert!(predicted.is_none_or(|next| next == self.source));
        Some((update.take(), edits))
    }

    fn observe_changes(
        &mut self,
        operation: impl FnOnce(&mut Self) -> Option<()>,
    ) -> Option<Vec<Edit>> {
        self.valid = false;
        let output = Rc::new(RefCell::new(Some(Vec::new())));
        let sink = output.clone();
        self.text.observe("patch", move |txn, event| {
            *sink.borrow_mut() = changes(event.delta(txn));
        });
        let result = operation(self);
        self.text.unobserve("patch");
        result?;
        let edits = output.take()?;
        for edit in &edits {
            Self::splice(&mut self.source, edit.start, edit.length, &edit.text)?;
        }
        self.valid = true;
        Some(edits)
    }

    fn snapshot(&self) -> Vec<u8> {
        // Include pending dependencies, including out-of-order deletes.
        self.doc
            .transact()
            .encode_state_as_update_v1(&StateVector::default())
    }

    fn diff(&self, bytes: &[u8]) -> Option<Vec<u8>> {
        let vector = StateVector::decode_v1(bytes).ok()?;
        Some(self.doc.transact().encode_diff_v1(&vector))
    }

    fn position(&self, offset: u32, before: bool) -> Option<Vec<u8>> {
        Self::boundary(&self.source, offset)?;
        let assoc = if before { Assoc::Before } else { Assoc::After };
        let index = self
            .text
            .sticky_index(&self.doc.transact(), offset, assoc)?;
        serde_json::to_vec(&index).ok()
    }

    fn resolve(&self, bytes: &[u8]) -> Option<u32> {
        let json: serde_json::Value = serde_json::from_slice(bytes).ok()?;
        // Yrs assumes every client ID fits in a JavaScript safe integer.
        for key in ["item", "type"] {
            if !json[key].is_null() && json[key]["client"].as_u64()? >= 1 << 53 {
                return None;
            }
        }
        let index: StickyIndex = serde_json::from_value(json).ok()?;
        let txn = self.doc.transact();
        let offset = index.get_offset(&txn)?;
        if !std::ptr::eq(offset.branch.as_ref(), self.text.as_ref()) {
            return None;
        }
        Self::boundary(&self.source, offset.index)?;
        Some(offset.index)
    }
}

#[cfg(test)]
mod tests;
