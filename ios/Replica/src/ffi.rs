//! Ownership and borrowing contracts are in include/Replica.h. No Rust panic
//! may cross into Swift. Catch at the ABI, even for malformed wire input.
use super::*;
use std::{
    ffi::c_void,
    panic::{AssertUnwindSafe, catch_unwind},
    ptr, slice,
};

#[repr(C)]
pub(crate) struct Bytes {
    ptr: *mut u8,
    len: usize,
}

fn checked<T>(f: impl FnOnce() -> Option<T>) -> Option<T> {
    catch_unwind(AssertUnwindSafe(f)).ok().flatten()
}

impl Bytes {
    pub(crate) fn result(f: impl FnOnce() -> Option<Vec<u8>>) -> Self {
        match checked(f) {
            Some(value) => {
                let len = value.len();
                Self {
                    ptr: Box::into_raw(value.into_boxed_slice()).cast(),
                    len,
                }
            }
            None => Self {
                ptr: ptr::null_mut(),
                len: 0,
            },
        }
    }
}

pub(crate) unsafe fn input<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(ptr, len) }
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_free(bytes: Bytes) {
    if !bytes.ptr.is_null() {
        unsafe {
            drop(Box::from_raw(ptr::slice_from_raw_parts_mut(
                bytes.ptr, bytes.len,
            )))
        };
    }
}

#[unsafe(no_mangle)]
extern "C" fn ld_new() -> *mut Replica {
    checked(|| Some(Box::into_raw(Box::new(Replica::new())))).unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_drop(replica: *mut Replica) {
    unsafe { drop(Box::from_raw(replica)) };
}

#[unsafe(no_mangle)]
extern "C" fn ld_client(r: &Replica) -> u64 {
    r.doc.client_id().get()
}

#[unsafe(no_mangle)]
extern "C" fn ld_text(r: &Replica) -> Bytes {
    Bytes::result(|| r.valid.then(|| r.source.to_string().into_bytes()))
}

#[unsafe(no_mangle)]
extern "C" fn ld_vector(r: &Replica) -> Bytes {
    Bytes::result(|| r.valid.then(|| r.doc.transact().state_vector().encode_v1()))
}

#[unsafe(no_mangle)]
extern "C" fn ld_snapshot(r: &Replica) -> Bytes {
    Bytes::result(|| r.valid.then(|| r.snapshot()))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_diff(r: &Replica, ptr: *const u8, len: usize) -> Bytes {
    Bytes::result(|| {
        r.valid.then_some(())?;
        r.diff(unsafe { input(ptr, len) })
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_edit(
    r: &mut Replica,
    start: u32,
    length: u32,
    ptr: *const u8,
    len: usize,
) -> Bytes {
    Bytes::result(|| {
        r.edit(
            start,
            length,
            std::str::from_utf8(unsafe { input(ptr, len) }).ok()?,
        )
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_edit_many(r: &mut Replica, ptr: *const u8, len: usize) -> Bytes {
    Bytes::result(|| {
        let edits: Vec<_> = serde_json::from_slice(unsafe { input(ptr, len) }).ok()?;
        r.edit_many(&edits)
    })
}

type Emit = extern "C" fn(*mut c_void, u32, u32, *const u8, usize);

fn deliver(edits: Vec<Edit>, context: *mut c_void, emit: Emit) {
    for edit in edits {
        emit(
            context,
            edit.start,
            edit.length,
            edit.text.as_ptr(),
            edit.text.len(),
        );
    }
}

#[unsafe(no_mangle)]
extern "C" fn ld_can_navigate(r: &Replica, redo: bool) -> bool {
    r.valid
        && r.history
            .as_ref()
            .is_some_and(|h| if redo { h.can_redo() } else { h.can_undo() })
}

#[unsafe(no_mangle)]
extern "C" fn ld_stop_capture(r: &mut Replica) {
    if let Some(history) = &mut r.history {
        history.reset();
    }
}

#[unsafe(no_mangle)]
extern "C" fn ld_refusal(r: &Replica) -> u8 {
    match r.refusal {
        None => 0,
        Some(Refusal::Size) => 1,
        Some(Refusal::HistorySize) => 2,
        Some(Refusal::Conversation) => 3,
    }
}

#[unsafe(no_mangle)]
extern "C" fn ld_navigate(
    r: &mut Replica,
    redo: bool,
    plain: bool,
    both: bool,
    context: *mut c_void,
    emit: Emit,
) -> Bytes {
    Bytes::result(|| {
        let (update, edits) = r.navigate(redo, plain, both)?;
        deliver(edits, context, emit);
        Some(update)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_apply(
    r: &mut Replica,
    ptr: *const u8,
    len: usize,
    context: *mut c_void,
    emit: Option<Emit>,
) -> bool {
    checked(|| {
        let edits = r.apply(unsafe { input(ptr, len) })?;
        if let Some(emit) = emit {
            deliver(edits, context, emit);
        }
        Some(true)
    })
    .unwrap_or(false)
}

#[unsafe(no_mangle)]
extern "C" fn ld_position(r: &Replica, offset: u32, before: bool) -> Bytes {
    Bytes::result(|| {
        r.valid.then_some(())?;
        r.position(offset, before)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ld_resolve(r: &Replica, ptr: *const u8, len: usize) -> i64 {
    checked(|| {
        r.valid.then_some(())?;
        r.resolve(unsafe { input(ptr, len) }).map(i64::from)
    })
    .unwrap_or(-1)
}
