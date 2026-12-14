# Specifications

External specifications znfsd relies on; those not collected are linked to their sources.

| File | Title | Source | Why it applies |
| --- | --- | --- | --- |
| [rfc1813.txt](rfc1813.txt) | RFC 1813: NFS Version 3 Protocol Specification | <https://www.rfc-editor.org/rfc/rfc1813> | NFS v3 and, in its appendix, MOUNT v3 |
| [rfc1094.txt](rfc1094.txt) | RFC 1094: NFS: Network File System Protocol Specification | <https://www.rfc-editor.org/rfc/rfc1094> | MOUNT version 1, in its appendix, whose NULL, EXPORT, and DUMP znfsd serves for `showmount` and macOS's `/net` |
| [rfc5531.txt](rfc5531.txt) | RFC 5531: RPC: Remote Procedure Call Protocol Specification Version 2 | <https://www.rfc-editor.org/rfc/rfc5531> | ONC RPC message format, record marking, and AUTH_SYS |
| [rfc4506.txt](rfc4506.txt) | RFC 4506: XDR: External Data Representation Standard | <https://www.rfc-editor.org/rfc/rfc4506> | Encoding of every RPC message |
| [rfc1833.txt](rfc1833.txt) | RFC 1833: Binding Protocols for ONC RPC Version 2 | <https://www.rfc-editor.org/rfc/rfc1833> | Portmapper v2, which znfsd serves and calls (its rpcbind v3 and v4 aren't used) |
| Not collected (system documentation) | `open_by_handle_at(2)` and `name_to_handle_at(2)`, Linux man-pages | <https://man7.org/linux/man-pages/man2/open_by_handle_at.2.html> | Linux kernel file handles, by which handles find files (`AT_HANDLE_CONNECTABLE`: Linux 6.13) |
| Not collected (system documentation) | `fsgetpath(2)`, macOS | <https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fsgetpath.2> | macOS paths by volume and inode, by which handles find files |
