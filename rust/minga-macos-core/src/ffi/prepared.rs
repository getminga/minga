//! Settling a packet ahead of time on the reader thread, and installing it on the main thread.
//!
//! The reader thread holds a `MingaCoreFork` (a copy of the session's state, `crate::state::Settled`) and settles each packet's deliveries on it into a `MingaPreparedPacket`: every step's settlement, status, effects and the editor, chrome and conversation it left. Nothing is committed there. The main thread installs each step into the session with `minga_core_install`, which takes the step's state only while the session's own state is the one the step was settled on; for any other step it receives the rest of the packet's deliveries with `minga_core_receive_prepared` and settles them the ordinary way.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::state::{PreparedPacket, SettleStep, Settled};

use super::{
    MingaByteBuffer, MingaChromeSnapshot, MingaConversationSnapshot, MingaCoreEffect,
    MingaCoreHandle, MingaDeliveries, MingaEditorSnapshot, MingaSettlement, ffi_effect,
    into_byte_buffer,
};

/// A copy of a session's state that the reader thread settles its next packet on. It never changes: preparing a packet settles on a copy of it.
pub struct MingaCoreFork(Settled);

/// One packet settled ahead of time on a fork; see the module documentation.
pub struct MingaPreparedPacket(PreparedPacket);

/// Returns a copy of the session's current state, which the caller owns and frees with `minga_core_fork_free`. NULL when `handle` is NULL.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_fork(handle: *const MingaCoreHandle) -> *mut MingaCoreFork {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live handle or NULL.
        let Some(core) = (unsafe { handle.as_ref() }) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(MingaCoreFork(core.0.fork())))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Frees a fork. Safe with NULL.
///
/// # Safety
/// If non-null, `fork` must come from `minga_core_fork` or `minga_prepared_packet_result_fork` and not yet be freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_fork_free(fork: *mut MingaCoreFork) {
    if fork.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `fork` came from `Box::into_raw` and is non-null.
        drop(unsafe { Box::from_raw(fork) });
    }));
}

/// The token of the state `fork` holds, or 0 for NULL. A session whose `minga_core_token` equals it holds the same state.
///
/// # Safety
/// If non-null, `fork` must be a live fork.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_fork_token(fork: *const MingaCoreFork) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live fork or NULL.
        unsafe { fork.as_ref() }.map_or(0, |fork| fork.0.token())
    }))
    .unwrap_or(0)
}

/// The token of the session's current state, or 0 for NULL.
///
/// # Safety
/// If non-null, `handle` must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_token(handle: *const MingaCoreHandle) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live handle or NULL.
        unsafe { handle.as_ref() }.map_or(0, |core| core.0.token())
    }))
    .unwrap_or(0)
}

/// Settles one packet's deliveries ahead of time on a copy of `fork`, and returns the prepared packet, which the caller owns and frees with `minga_prepared_packet_free`. Takes ownership of `deliveries` (freed even when `fork` is NULL). NULL when either is NULL.
///
/// # Safety
/// If non-null, `fork` must be a live fork; `deliveries`, if non-null, must come from `minga_framer_next_packet` and not have been freed or received.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_fork_prepare(
    fork: *const MingaCoreFork,
    deliveries: *mut MingaDeliveries,
) -> *mut MingaPreparedPacket {
    if deliveries.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `deliveries` came from `Box::into_raw` and ownership moves here.
        let MingaDeliveries(deliveries, over_budget) = *unsafe { Box::from_raw(deliveries) };
        // SAFETY: the caller guarantees a live fork or NULL.
        let Some(fork) = (unsafe { fork.as_ref() }) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(MingaPreparedPacket(
            fork.0.prepare(deliveries, over_budget),
        )))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Frees a prepared packet. Safe with NULL.
///
/// # Safety
/// If non-null, `packet` must come from `minga_core_fork_prepare` and not yet be freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_free(packet: *mut MingaPreparedPacket) {
    if packet.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `packet` came from `Box::into_raw` and is non-null.
        drop(unsafe { Box::from_raw(packet) });
    }));
}

/// The number of steps (deliveries) in the packet, or 0 for NULL.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_step_count(
    packet: *const MingaPreparedPacket,
) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live packet or NULL.
        unsafe { packet.as_ref() }.map_or(0, |packet| packet.0.steps().len())
    }))
    .unwrap_or(0)
}

/// What settling step `index` did, as `minga_core_settle_step` reports it: 1 for commands outside a transaction, 2 for a settled frame written into `out`, and 255 for invalid arguments.
///
/// # Safety
/// `packet`, if non-null, must be a live prepared packet; `out` must be valid or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_step(
    packet: *const MingaPreparedPacket,
    index: usize,
    out: *mut MingaSettlement,
) -> u8 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live packet or NULL.
        let Some(step) = (unsafe { packet.as_ref() }).and_then(|p| p.0.steps().get(index)) else {
            return 255;
        };
        match step.step() {
            SettleStep::Exhausted => 0,
            SettleStep::OutOfBand => 1,
            SettleStep::Settled(settlement) => {
                if out.is_null() {
                    return 255;
                }
                // SAFETY: `out` was checked non-null.
                unsafe { *out = settlement.into() };
                2
            }
        }
    }))
    .unwrap_or(255)
}

/// Pops the next effect step `index` queued into `out_effect`; free it with `minga_core_free_effect`. False when none is left.
///
/// # Safety
/// `packet`, if non-null, must be a live prepared packet that no other thread uses during the call; `out_effect` must be valid or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_take_effect(
    packet: *mut MingaPreparedPacket,
    index: usize,
    out_effect: *mut MingaCoreEffect,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out_effect.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees a live packet or NULL, used by this call alone.
        let Some(step) = (unsafe { packet.as_mut() }).and_then(|p| p.0.step_mut(index)) else {
            return false;
        };
        let Some(effect) = step.take_effect() else {
            return false;
        };
        // SAFETY: `out_effect` was checked non-null.
        unsafe { *out_effect = ffi_effect(effect) };
        true
    }))
    .unwrap_or(false)
}

/// Pops the next status step `index` queued, framed as `{:packet, 4}`, into `out_buf`; free it with `minga_core_free_bytes`. False when none is left.
///
/// # Safety
/// `packet`, if non-null, must be a live prepared packet that no other thread uses during the call; `out_buf` must be valid or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_take_outbound(
    packet: *mut MingaPreparedPacket,
    index: usize,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out_buf.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees a live packet or NULL, used by this call alone.
        let Some(step) = (unsafe { packet.as_mut() }).and_then(|p| p.0.step_mut(index)) else {
            return false;
        };
        let Some(bytes) = step.take_outbound() else {
            return false;
        };
        // SAFETY: `out_buf` was checked non-null.
        unsafe { *out_buf = into_byte_buffer(bytes) };
        true
    }))
    .unwrap_or(false)
}

/// The settled state after step `index`, or NULL for NULL or an index past the last step.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
unsafe fn step_state<'a>(packet: *const MingaPreparedPacket, index: usize) -> Option<&'a Settled> {
    // SAFETY: the caller guarantees a live packet or NULL.
    unsafe { packet.as_ref() }
        .and_then(|p| p.0.steps().get(index))
        .map(|step| step.settled())
}

/// The chrome step `index` left, as a new snapshot the caller frees with `minga_chrome_snapshot_free`. NULL for NULL or an index past the last step.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_chrome_snapshot(
    packet: *const MingaPreparedPacket,
    index: usize,
) -> *mut MingaChromeSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        match unsafe { step_state(packet, index) } {
            Some(state) => Box::into_raw(Box::new(MingaChromeSnapshot(state.chrome_snapshot()))),
            None => ptr::null_mut(),
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// The editor step `index` left, as a new snapshot the caller frees with `minga_editor_snapshot_free`. NULL for NULL or an index past the last step.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_editor_snapshot(
    packet: *const MingaPreparedPacket,
    index: usize,
) -> *mut MingaEditorSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        match unsafe { step_state(packet, index) } {
            Some(state) => Box::into_raw(Box::new(MingaEditorSnapshot::of(state))),
            None => ptr::null_mut(),
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// The agent conversation step `index` left, as a new snapshot the caller frees with `minga_conversation_snapshot_free`. NULL for NULL or an index past the last step.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_conversation_snapshot(
    packet: *const MingaPreparedPacket,
    index: usize,
) -> *mut MingaConversationSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        match unsafe { step_state(packet, index) } {
            Some(state) => Box::into_raw(Box::new(MingaConversationSnapshot(
                state.conversation_snapshot(),
            ))),
            None => ptr::null_mut(),
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// The state the packet's last step left, as a new fork the caller frees with `minga_core_fork_free`: the reader prepares its next packet on it. NULL for NULL.
///
/// # Safety
/// If non-null, `packet` must be a live prepared packet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_prepared_packet_result_fork(
    packet: *const MingaPreparedPacket,
) -> *mut MingaCoreFork {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live packet or NULL.
        match unsafe { packet.as_ref() } {
            Some(packet) => Box::into_raw(Box::new(MingaCoreFork(packet.0.result().clone()))),
            None => ptr::null_mut(),
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// Installs step `index` of `packet` into the session: the session takes the state the step left, only while its own state is the one the step was settled on and no delivery waits before it. Returns whether it did; false changes nothing.
///
/// # Safety
/// `handle` and `packet`, if non-null, must be live, and no other thread may use either during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_install(
    handle: *mut MingaCoreHandle,
    packet: *const MingaPreparedPacket,
    index: usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live pointers or NULL, used by this call alone.
        let (Some(core), Some(packet)) = (unsafe { handle.as_mut() }, unsafe { packet.as_ref() })
        else {
            return false;
        };
        packet
            .0
            .steps()
            .get(index)
            .is_some_and(|step| core.0.install(step))
    }))
    .unwrap_or(false)
}

/// Hands the session the deliveries of `packet` from step `from` on, to settle with `minga_core_settle_step`: the ordinary path for a packet whose steps it could not install. A delivery already handed over is not handed over again.
///
/// # Safety
/// `handle` and `packet`, if non-null, must be live, and no other thread may use either during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_receive_prepared(
    handle: *mut MingaCoreHandle,
    packet: *mut MingaPreparedPacket,
    from: usize,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live pointers or NULL, used by this call alone.
        if let (Some(core), Some(packet)) = (unsafe { handle.as_mut() }, unsafe { packet.as_mut() })
        {
            core.0.receive_prepared(&mut packet.0, from);
        }
    }));
}
