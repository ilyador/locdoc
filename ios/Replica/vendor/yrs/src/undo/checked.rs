// Locdoc's native editor uses a single, unformatted, UTF-16 Y.Text.
// Keep validation and application in one transaction so they use the same
// materialized items, including the live redone links omitted by snapshots.
use super::*;
use crate::{block::ItemContent, types::Delta, Any, Out};

impl UndoManager<()> {
    /// Navigate one step in a single plain Y.Text. A rejected step leaves
    /// both stacks intact, including skipped entries deleted by a peer.
    /// Returns None on refusal, otherwise whether a step was applied.
    pub fn navigate_text_if(
        &mut self,
        redo: bool,
        mut accept: impl FnMut(&[Delta]) -> bool,
    ) -> Option<bool> {
        let state = self.inner_mut();
        assert_eq!(state.docs.len(), 1);
        assert_eq!(state.scope.len(), 1);
        let text = *state.scope.iter().next().unwrap();
        let origin = Origin::from(state as *mut Inner<()> as usize);
        let (stack, other) = if redo {
            (&mut state.redo_stack, &state.undo_stack)
        } else {
            (&mut state.undo_stack, &state.redo_stack)
        };
        for index in (0..stack.len()).rev() {
            let item = &stack[index];
            let Some(doc) = state.docs.get(&item.doc) else {
                continue;
            };
            let mut txn = doc.transact_mut_with(origin.clone());
            let Some(targets) = Self::targets(item, &mut txn, &state.scope) else {
                continue;
            };
            if targets.0.is_empty() && targets.1.is_empty() {
                continue;
            }
            let delta = text_delta(&text, &targets.0, &targets.1)?;
            if !accept(&delta) {
                return None;
            }

            stack.truncate(index + 1);
            let item = stack.pop().unwrap();
            state.last_change = 0;
            state.undoing = !redo;
            state.redoing = redo;
            let changed = Self::apply_targets(
                item,
                txn,
                stack,
                other,
                &mut state.observer_popped,
                !redo,
                origin,
                targets,
            );
            state.undoing = false;
            state.redoing = false;
            state.last_change = 0;
            return Some(changed);
        }
        stack.clear();
        Some(false)
    }
}

// In flat text, ItemPtr::redo inserts immediately before the tombstone.
// Traverse in document order, irrespective of the order in which restored
// items receive new clocks. Retains separate disjoint edits.
fn text_delta(
    branch: &Branch,
    restore: &HashSet<ItemPtr>,
    remove: &[ItemPtr],
) -> Option<Vec<Delta>> {
    let remove: HashSet<_> = remove.iter().copied().collect();
    let mut next = branch.start;
    let mut delta = Vec::new();
    let mut retained = 0;
    while let Some(item) = next {
        next = item.right;
        let operation = if remove.contains(&item) {
            Delta::Deleted(item.len())
        } else if restore.contains(&item) && item.redone.is_none() {
            let ItemContent::String(value) = &item.content else {
                return None;
            };
            Delta::Inserted(Out::Any(Any::String(value.as_str().into())), None)
        } else {
            if !item.is_deleted() && item.is_countable() {
                retained += item.len()
            }
            continue;
        };
        if retained != 0 {
            delta.push(Delta::Retain(retained, None));
            retained = 0;
        }
        delta.push(operation);
    }
    Some(delta)
}
