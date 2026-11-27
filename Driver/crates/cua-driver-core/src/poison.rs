// SPDX-License-Identifier: MIT

//! Locks that outlive a panic in a holder.
//!
//! A panic while a std lock is held poisons it, and `lock().unwrap()` then
//! panics in every later caller, which turns one failed tool call into a
//! driver that refuses all work until the process restarts. The state these
//! locks guard changes in single steps (map inserts and removes, plain field
//! stores), so a holder that panicked leaves it whole and the next caller
//! takes it as it is. State that cannot be trusted after a panic resets
//! itself instead (see `SnapshotStore::state`).

use std::sync::{
    Mutex, MutexGuard, PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard, TryLockError,
};

pub trait MutexUnpoisoned<T: ?Sized> {
    fn lock_unpoisoned(&self) -> MutexGuard<'_, T>;
    /// `None` only while another thread holds the lock.
    fn try_lock_unpoisoned(&self) -> Option<MutexGuard<'_, T>>;
}

impl<T: ?Sized> MutexUnpoisoned<T> for Mutex<T> {
    fn lock_unpoisoned(&self) -> MutexGuard<'_, T> {
        self.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn try_lock_unpoisoned(&self) -> Option<MutexGuard<'_, T>> {
        match self.try_lock() {
            Ok(guard) => Some(guard),
            Err(TryLockError::Poisoned(poisoned)) => Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }
}

pub trait RwLockUnpoisoned<T: ?Sized> {
    fn read_unpoisoned(&self) -> RwLockReadGuard<'_, T>;
    fn write_unpoisoned(&self) -> RwLockWriteGuard<'_, T>;
}

impl<T: ?Sized> RwLockUnpoisoned<T> for RwLock<T> {
    fn read_unpoisoned(&self) -> RwLockReadGuard<'_, T> {
        self.read().unwrap_or_else(PoisonError::into_inner)
    }

    fn write_unpoisoned(&self) -> RwLockWriteGuard<'_, T> {
        self.write().unwrap_or_else(PoisonError::into_inner)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn poison<L: Send + Sync + 'static>(lock: Arc<L>, hold: fn(&L)) {
        let joined = std::thread::spawn(move || hold(&lock)).join();
        assert!(joined.is_err(), "the holder must panic");
    }

    #[test]
    fn a_poisoned_mutex_keeps_its_value_and_stays_usable() {
        let lock = Arc::new(Mutex::new(vec![1]));
        poison(lock.clone(), |lock| {
            let mut guard = lock.lock().unwrap();
            guard.push(2);
            panic!("holder panics");
        });
        assert!(lock.is_poisoned());
        assert_eq!(*lock.lock_unpoisoned(), [1, 2]);
        lock.lock_unpoisoned().push(3);
        assert_eq!(*lock.try_lock_unpoisoned().unwrap(), [1, 2, 3]);
    }

    #[test]
    fn try_lock_is_none_only_while_held() {
        let lock = Mutex::new(0);
        let held = lock.lock_unpoisoned();
        assert!(lock.try_lock_unpoisoned().is_none());
        drop(held);
        assert!(lock.try_lock_unpoisoned().is_some());
    }

    #[test]
    fn a_poisoned_rwlock_reads_and_writes() {
        let lock = Arc::new(RwLock::new(1));
        poison(lock.clone(), |lock| {
            let _guard = lock.write().unwrap();
            panic!("holder panics");
        });
        assert!(lock.is_poisoned());
        *lock.write_unpoisoned() += 1;
        assert_eq!(*lock.read_unpoisoned(), 2);
    }
}
