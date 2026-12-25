# Specifications

External specifications znfsd relies on; system documentation is linked, not collected.

| File | Title | Source | Why it applies |
| --- | --- | --- | --- |
| [rfc1813.txt](rfc1813.txt) | RFC 1813: NFS Version 3 Protocol Specification | <https://www.rfc-editor.org/rfc/rfc1813> | NFS v3, and MOUNT v3 in its appendix |
| [rfc1094.txt](rfc1094.txt) | RFC 1094: NFS: Network File System Protocol Specification | <https://www.rfc-editor.org/rfc/rfc1094> | MOUNT v1, in its appendix: NULL, EXPORT, and DUMP, for `showmount` and macOS's `/net` |
| [rfc5531.txt](rfc5531.txt) | RFC 5531: RPC: Remote Procedure Call Protocol Specification Version 2 | <https://www.rfc-editor.org/rfc/rfc5531> | ONC RPC messages, record marking, and AUTH_SYS |
| [rfc4506.txt](rfc4506.txt) | RFC 4506: XDR: External Data Representation Standard | <https://www.rfc-editor.org/rfc/rfc4506> | every RPC message's encoding |
| [rfc1833.txt](rfc1833.txt) | RFC 1833: Binding Protocols for ONC RPC Version 2 | <https://www.rfc-editor.org/rfc/rfc1833> | portmapper v2, served and called (not rpcbind v3 or v4) |
| | `open_by_handle_at(2)` and `name_to_handle_at(2)`, Linux man-pages | <https://man7.org/linux/man-pages/man2/open_by_handle_at.2.html> | Linux kernel handles, which find files (`AT_HANDLE_CONNECTABLE`: Linux 6.13) |
| | `fsgetpath(2)`, macOS | <https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fsgetpath.2> | macOS paths by volume and inode, which find files |
