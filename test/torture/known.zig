//! Cases failing for open protocol-test findings ([DEVELOPMENT.md]'s
//! Protocol test findings), with why. Judged as profile `znfsd`, such a
//! case's failure is expected (`XFAIL`), not counted as one, so CI runs
//! every case; its passing (`XPASS`) fails the run, so the entry leaves
//! this list with its fix. The self-tests skip them.

pub const failures = [_]struct { name: []const u8, why: []const u8 }{};

/// Why `name` is expected to fail, if it is.
pub fn why(name: []const u8) ?[]const u8 {
    for (failures) |f| if (std.mem.eql(u8, f.name, name)) return f.why;
    return null;
}

const std = @import("std");
