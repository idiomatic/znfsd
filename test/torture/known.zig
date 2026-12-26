//! Cases failing for open protocol-test findings (recorded in
//! [DEVELOPMENT.md] while open), with why. Judged as profile `znfsd`, such a
//! case's failure is expected (`XFAIL`), not counted as one, so CI runs
//! every case; its passing (`XPASS`) fails the run, so the entry leaves
//! this list with its fix. The self-tests skip them.

pub const Failure = struct { name: []const u8, why: []const u8 };

pub const failures = [_]Failure{};

/// Why `name` is expected to fail, if `list` says it is.
pub fn why(list: []const Failure, name: []const u8) ?[]const u8 {
    for (list) |f| if (std.mem.eql(u8, f.name, name)) return f.why;
    return null;
}

const std = @import("std");
