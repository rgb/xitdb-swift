// What must not compile, sixth file: a lock that may be missing given to a
// storage, and a case named `none`.
//
// No lock is a case of `FileLock`, `unlocked`, and a storage's `lock:` takes
// a lock and no optional. So a word read from text that names no lock is
// refused by the compiler where it is passed on unhandled, and does not
// open the file with no lock, as a misspelt word did while no lock was
// `nil` (the first client's finding 1 of 0.7.0). And no case of the four
// types a file storage is opened with is named `none`, which beside an
// optional is the optional's own: the word `none` is `unlocked` and
// `unsynced`. `scripts/must-not-compile.sh` type-checks this file against
// the built library: each marked line must be refused, with the compiler's
// words that follow its mark, and nothing else may be refused.
//
// What a program writes in their place is in `Accepted.swift`.

import XitDB

func refusedLocks(path: String, word: String) throws {
    // `nil` is no lock to give.
    _ = try FileStorage(path: path, access: .create, lock: nil)  // must not compile: 'nil' is not compatible with expected argument type 'FileLock'
    _ = try BufferedFileStorage(path: path, access: .create, lock: nil)  // must not compile: 'nil' is not compatible with expected argument type 'FileLock'
    _ = try ReadOnlyFileStorage(path: path, lock: nil)  // must not compile: 'nil' is not compatible with expected argument type 'FileLock'
    _ = try ReadOnlyDatabase(path: path, lock: nil)  // must not compile: 'nil' is not compatible with expected argument type 'FileLock'

    // A word that may name no lock is not passed on as it is.
    _ = try FileStorage(path: path, access: .create, lock: FileLock(rawValue: word))  // must not compile: value of optional type 'FileLock?' must be unwrapped
    _ = try BufferedFileStorage(path: path, access: .create, lock: FileLock(rawValue: word))  // must not compile: value of optional type 'FileLock?' must be unwrapped
    _ = try ReadOnlyFileStorage(path: path, lock: FileLock(rawValue: word))  // must not compile: value of optional type 'FileLock?' must be unwrapped
    _ = try ReadOnlyDatabase(path: path, lock: FileLock(rawValue: word))  // must not compile: value of optional type 'FileLock?' must be unwrapped
    let read: FileLock? = FileLock(rawValue: word)
    _ = try ReadOnlyDatabase(path: path, lock: read, hashSize: 32)  // must not compile: value of optional type 'FileLock?' must be unwrapped
}

func refusedNone(path: String) throws {
    // No case is named `none`: not the lock's, not the durability's.
    _ = try FileStorage(path: path, access: .create, lock: .none)  // must not compile: type 'FileLock' has no member 'none'
    _ = try FileStorage(path: path, access: .create, durability: .none)  // must not compile: type 'Durability' has no member 'none'
    _ = try BufferedFileStorage(path: path, access: .create, durability: .none)  // must not compile: type 'Durability' has no member 'none'
    let lock = FileLock.none  // must not compile: type 'FileLock' has no member 'none'
    let level = Durability.none  // must not compile: type 'Durability' has no member 'none'
    _ = (lock, level)
}

func refusedSwitch(lock: FileLock) -> Bool {
    // A lock is one of three.
    switch lock {  // must not compile: switch must be exhaustive
    case .shared: false
    case .exclusive: true
    }
}
