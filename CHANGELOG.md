# Changelog

Changes that apps can notice, newest first, in the style of [Keep a Changelog](https://keepachangelog.com). The
versions follow [Semantic Versioning](https://semver.org); until 1.0.0 a minor version may change the API.

## Unreleased

## 0.8.0 (2026-12-04)

### Removed

- `DNSServerType.quad9`. Quad9 refuses every lookup that leaves through an exit in France (extended DNS error 18,
  "Service unavailable due to French legal constraints"), over DNS over HTTPS too, so names fail to resolve through any
  exit there. A `switch` over `DNSServerType` loses the case, and a stored raw value `"quad9"` no longer decodes. Resolvers
  that are all Quad9's (9.9.9.9, 149.112.112.112), in any configuration, such as the proxy engines' list or a
  WireGuard profile's DNS line an earlier version stored, count as the default provider's, so the tunnel looks names
  up at Cloudflare over HTTPS rather than at Quad9 in plain DNS. `SplitTunnelTraffic.excluded` no longer keeps Quad9's
  two addresses in the tunnel.

### Fixed

- Xray and V2Ray connections over WebSocket with TLS carry no traffic on a node that picks h2 when it is offered: the
  configuration offered ALPN h2 and http/1.1, a list Xray-core keeps for a WebSocket handshake, so such a node picks h2
  and the WebSocket upgrade fails. `StreamSettings.TLS.alpn` is now optional and nil by default, so
  no ALPN is sent and Xray-core picks each transport's own (http/1.1 for WebSocket and HTTPUpgrade, the fingerprint's
  list for gRPC and TCP). Code that read `alpn` as an array reads an optional now. A stored configuration whose `alpn`
  is exactly h2 and http/1.1, the earlier default, decodes with none, so a system start or a restart from it gets the
  fix too. A configuration this version stores has no `alpn` key when it is nil, which 0.7.0 cannot decode.

## 0.7.0 (2026-12-03)

### Added

- `DirectFirstTransport(configuration:fallback:connectLimit:)`: sends each request to `configuration.backendURL` first,
  and through `fallback`, such as a `MirroredTransport`, only when that send never reached the host. A send the host has
  not started on (taken its body or begun its answer) within `connectLimit`, 5 s by default, is stopped; it goes through
  `fallback` if its connection never came up, and ends as a timeout if the host may have it (a request without a body
  shows no start before its answer). A request that may have reached the host ends with the host's failure, unless it is
  a GET not marked sent at most once. The host's answer, whatever its status, is the request's; the fallback gets what
  is left of the request's timeout.
- `APITarget.isSentAtMostOnce` (`false` by default): a request the backend must get at most once. Once it may have
  reached an endpoint (its first bytes went out, or any answer came, a 408 or 5xx included), `MirroredTransport` and
  `DirectFirstTransport` send it to no other endpoint, nor to the same one again, and it ends with that endpoint's
  answer or failure; a silent endpoint's GET marked so is not raced. A send whose connection never came up still goes to
  another endpoint. Each send of it gets a fresh connection, so a pooled one the server already closed cannot take its
  first bytes and then fail it.
- `TunnelsServiceError.cancelled`: cancelling the task of `TunnelManager.start(from:)` or `restart()`, or calling
  `stop()` while one runs or waits for its turn, ends it with this error. What the start began is stopped, on-demand
  is turned off, and no error is sent on `events()`; a restart ended before it stopped the running tunnel leaves that
  tunnel as it is. A `switch` over `TunnelsServiceError` must handle the new case.
- `TunnelManager.connectedDate()`: when the running connection connected, by the extension's own clock; nil while
  the tunnel is not connected. The system's date moves later by the time the device slept since the connect, so it
  is used only for an extension from an earlier version, which gives no start of its own within a second. A subclass
  of `ProxyPacketTunnelProvider` or `WireGuardPacketTunnelProvider` that overrides `handleAppMessage(_:)` has to
  return `super`'s answer for the messages it does not handle itself, or the system's date is used.
- `TunnelManager.waitUntilReady(since:timeout:)`: after a network change, waits for a WireGuard handshake made since
  the given date; the proxy engines are ready at once.
- `TunnelManager.deviceNetwork()` and `DeviceNetwork`: the device's own network, read from one path per interface
  type (Wi-Fi, wired, cellular), so a VPN that holds the default route does not hide it: offline only when none can
  carry traffic, else online on the interface in use, so another interface reads as another network. From offline it
  reads online only once the default path is not unsatisfied too, as the API's requests need. Each path report is
  logged.
- `Country.isLocked`: the backend marks the country as locked for the device.
  `NodeCatalogClient.countriesIncludingLocked` lists those countries after the others, marked; everywhere else, a
  stored copy without the mark included, it is false.
- `Server.latitude` and `Server.longitude`, in degrees: both nil for 0, 0, for only one of them, for one out of range,
  and when neither was sent (a server stored by an earlier version).
- `NodeCatalogClient.cityServers(cityID, nodeTypes, offset)`: a page of a city's servers, at most
  `NodeCatalogClient.cityServersPageSize` (100) from `offset` (a negative one counts as 0); a shorter page is the
  last.
- Connect On Demand: `TunnelSettingsProviding.isConnectOnDemandEnabled` (default `true`, as before) is read at every
  start, `restart()` included. Off, a start enables the profile with the system's on-demand off, so a tunnel that
  drops stays down. `TunnelManager.setConnectOnDemand(_:)` applies a change to the saved profile without starting or
  stopping the tunnel; turned on while the tunnel is down, it waits for the next start.

### Changed

- Cancelling the task of `TunnelManager.start(from:)` or `restart()`, or calling `stop()` while one runs or waits for
  its turn, now ends it with `TunnelsServiceError.cancelled` instead of a failure, and stops what it began.
- `TunnelManager` runs one start at a time: `start(from:)` and `restart()` begin once the start before them has ended,
  its cleanup included.
- `NodeCatalogClient.servers` returns a city's first 100 servers, the first page of `cityServers`; it asked for no
  `limit` before.
- `NodeCatalogClient.init` takes `countriesIncludingLocked` and `cityServers`.
- The Xray extension handshakes a second time with an `XSecurity.autodetect` node whose first handshake does not
  complete, before it falls back to plaintext, so one lost handshake no longer starts a node that needs TLS without
  it. A node that answers neither handshake starts once both have timed out (3 seconds each); a start cancelled
  meanwhile makes no second handshake.
- `TLSLeafProbe` waits, within its timeout, while the device has no network (a network change under way) instead of
  failing at once; a refused connection still fails at once. The extension logs the probe's wait, its second
  handshake and the security it chose at the `notice` level.
- A subclass of `SplitTunnelProxyProvider` that overrides `handleAppMessage(_:)` now has to return `super`'s answer
  for the messages it does not handle itself: `SplitTunnelManager` takes only the message itself as the setting
  read, and restarts a proxy that answers anything else.

### Fixed

- `SplitTunnelManager.apply(_:)` restarts a running proxy that answers the new setting's message with anything but
  that message, nothing included. Such an answer counted as the setting taken, so the proxy could keep the old one
  until its next start.

## 0.6.0 (2026-11-23)

### Added

- `TunnelsServiceError.refusedNodeAddress`: `TunnelManager.start(from:)` refuses a node whose address
  `ConnectionCredentials` would not decode, so credentials built by hand get the same checks.
- `APIError.Reason.tooManyRequests`: the backend's `tooManyRequests` code (429: too many registrations from one
  address, or credentials requests from one device). It is not transient and reveals no device state; a 429 without
  the code has no reason. A `switch` over `APIError.Reason` must handle the new case.
- `TunnelManager.forgetStoredConfiguration()`: deletes every engine's stored configuration — WireGuard's file,
  Xray's source and Hysteria's configuration — each with the directory that holds it. `restart()` then throws
  `.noStoredConfiguration`. It touches neither the tunnel profile nor a running tunnel, so an on-demand start by
  the system fails until a start writes a configuration again; stop the tunnel before the call to avoid that.

### Changed

- `TunnelManager.stop()` turns on-demand off also when the tunnel is already down, as between two starts the system
  makes, which costs it a save of the profile; with on-demand already off it still returns at once.
- A VPN profile whose engine has no stored configuration is kept, with on-demand turned off, when the first
  `TunnelManager` call of a process loads the profiles; a WireGuard profile was removed, which made the system ask
  for the VPN permission again at the next start, and a proxy engine's kept on-demand on.
- An Xray or Hysteria tunnel records its node in `TunnelStateStore` as the addresses its host name resolved to,
  comma-separated, so `TunnelManager.connectedNode()` returns that list and the macOS split-tunnel proxy leaves those
  addresses out with no lookup of its own. A WireGuard tunnel still records its host as written: WireGuardKit does
  not expose the address it dials, so the proxy still looks a name up.
- A proxy tunnel's DNS settings are set after `ProxyPacketTunnelProvider.makeNetworkSettings(network:)` returns,
  over whatever it set: a subclass that builds its own settings gets the provider's DNS over HTTPS without setting
  it, and DNS it sets itself is replaced.
- Each engine's stored tunnel configuration is written with `completeFileProtectionUntilFirstUserAuthentication`,
  so it is readable from the device's first unlock on, and the directory holding them is excluded from device
  backups. Files an extension writes elsewhere, such as the SOCKS5 proxy's generated settings in its own caches,
  are unchanged.
- The backend's `serverInactive` code (503: the server takes no connections now) reads as
  `APIError.Reason.serverUnavailable`, whose raw value is now `serverInactive`, instead of `temporaryUnavailable`.
  Both reasons are transient.
- On iOS and tvOS an Xray, V2Ray or Hysteria tunnel keeps fewer than 100 connections open, TCP and UDP together: the
  one that reaches 100 closes the one quiet the longest, which had stayed open until its idle timeout.
  hev-socks5-tunnel carries its upstream fix that keeps a burst of new connections from passing the cap.
- Every tunnel's lookups through the system's resolver go over HTTPS (DNS over HTTPS) to the chosen
  `DNSServerType`, inside the tunnel, so a node can no longer read or answer them. The packet tunnel providers set
  `NEDNSOverHTTPSSettings` with the provider's endpoint, named by one of its resolvers' addresses
  (`https://1.1.1.1/dns-query`), that address as the only server and every domain matched. Each time the settings are
  made they name the provider's other address than the time before (`https://1.0.0.1/dns-query` after
  `https://1.1.1.1/dns-query`, kept in App Group defaults; its first address after another provider's), so no two
  settings in a row share an endpoint host, and settings two apart name the same one. They are made for the
  resolvers the app stored (`TunnelManager.start(from:)`, `restart()`, and a system start from an earlier version's
  configuration), and log which settings a start got. The system's resolver never falls back to plain DNS: where
  the provider's HTTPS endpoint cannot be reached, names do not resolve. A program's own queries on port 53 are
  unchanged: they travel through the tunnel as plain DNS. A WireGuard configuration whose DNS servers are not one
  provider's keeps plain DNS.
- `WireGuardAdapter.init(with:dnsSettings:logHandler:)` takes the tunnel's DNS settings from its owner
  (`dnsSettings`, nil by default), which is how `WireGuardPacketTunnelProvider` sets DNS over HTTPS.
- An AmneziaWG node sets `S1`–`S4`, `H1`–`H4` and `I1`–`I5` only: `ConnectionCredentials` reads no other key from
  the handshake's `awg` dictionary, and `TunnelManager.start(from:)` drops any other key of
  `AmneziaWGEndpoint.parameters`, credentials built by hand included. The junk packets (`Jc`, `Jmin`, `Jmax`) are the
  SDK's own (`AmneziaWGJunkDefaults`), and the timing keys keep the engine's defaults.
- An `XRAY` inbound is dialled only when its values are ones Xray-core accepts: a TLS pin is one SHA-256 digest in
  hex (colons allowed), and a REALITY public key is 32 bytes in unpadded base64url, its short ID up to 16 hex digits
  in pairs, and its server name empty or a host name.
- The packet tunnel providers' log files (`ExtensionLogFile`) and their recorded start errors keep each entry on one
  line: line breaks and other control characters in a message are escaped, so text an engine quotes from a node
  cannot add lines that read as entries of their own.
- `Server.name` and `City.name` are decoded without format characters (such as bidi overrides) or control
  characters, and cut to 100 characters and 400 Unicode scalars.
- A WireGuard or AmneziaWG tunnel to a backend node lets the system pick its local UDP port, instead of binding the
  node's port on every interface of the device.

### Fixed

- A node given as a host name is resolved before every start — `TunnelManager.start(from:)`, and each packet
  tunnel provider when the system starts it, so `restart()` and on-demand starts too — and refused when any address
  it resolves to is not public (the ranges below). The engine is still given the name and looks it up again when it
  dials, so a resolver that answers differently the second time is not caught; a name that resolves to nothing is
  left to the engine. The address ranges are also checked on those provider starts, not only in `start(from:)`.
- A node's address must lead to the internet: `ConnectionCredentials` no longer decodes, and
  `TunnelManager.start(from:)` no longer starts, a node at an address of the device itself, a private or shared
  network (10/8, 100.64/10, 172.16/12, 192.168/16, fc00::/7), a link (169.254/16, fe80::/10), multicast, the
  benchmarking range (198.18/15), the 0/8, 240/4 or IPv4-mapped ranges, or an IPv4-compatible (`::a.b.c.d`) or NAT64
  (`64:ff9b::/96`) address whose IPv4 is one of those. An IPv4 address must be four decimal numbers, and a host
  name's last label must start with a letter, so forms such as `127.1` or `0x7f000001` are refused.
- An AmneziaWG node's values cannot crash the WireGuard extension or add settings: `applyAmneziaWG(_:)` refuses a
  value with a line break or control character, an `S4` above 388 (past which a packet no longer fits the engine's
  1700-byte buffer on iOS and tvOS), and an `I1`–`I5` that is not `<b>`, `<t>`, `<r>`, `<rc>` and `<rd>` tags with
  sizes from 0, at most 1280 bytes. A refused value is logged by its key and length only.
- A Hysteria node that sends `insecure` without a certificate pin (`HysteriaEndpoint.tlsPin`) must show a
  certificate the system trusts for its name: the flag no longer switches certificate checking off, which let a party
  on the network path take the tunnel over. A pinned node is still checked against its pin alone.
- A WireGuard or AmneziaWG tunnel whose runtime configuration lists no peer fails its start as one whose peer never
  answers does (`TunnelActivationError.handshakeTimedOut`), instead of staying connected with no traffic.
- An Xray or Hysteria tunnel whose packet engine (hev-socks5-tunnel) stops on its own cancels itself
  (`cancelTunnelWithError(_:)`) instead of staying connected with nothing reading its packets.
- No request of the SDK follows an HTTP redirect: the API's, the mirror lists' and the health checks' sessions take
  a redirect as the answer, so the device token goes only to the host asked. Every redirect status (301, 302, 303,
  307, 308) reads as `APIError.Reason.redirectionError`, which is transient.
- The SNI mirror route checks every length its peer declares, in the certificate and in a chunked answer, against
  the bytes it sent, and reads at most 16 MiB of an answer: a malformed certificate or chunk size no longer traps.
- An Xray node whose REALITY answer fails verification can no longer make LibXray download without end: the REALITY
  client closes the connection instead of browsing the site that answered, which read every page whole, kept every
  link it found and left the connection open.
- An Xray or V2Ray node dialled over WebSocket or HTTPUpgrade can no longer fill memory with a handshake response that
  never ends: LibXray's two dialers fail once the node has sent 64 KiB before the handshake ends, and HTTPUpgrade waits
  at most 8 s for the response, as WebSocket did, unless it dials through another outbound (`dialerProxy`, as
  ClientHello fragmentation does), whose connection ignores read deadlines.
- An Xray node dialled over XHTTP, or an Xray or V2Ray node dialled over gRPC, can no longer make LibXray hold
  megabytes of its answers: the XHTTP dialer accepts at most 64 KiB of response headers over HTTP/1.1 and HTTP/2, and
  the gRPC dialer at most 8 KiB of response headers and, in Tun mode, messages of at most 32 KiB. A larger answer
  fails its request, and a gRPC header block far past the limit the connection to the node. Go's limits were 10 MB of
  headers, 16 MB over gRPC, and 4 MiB per gRPC message, which gRPC's TunMulti mode keeps. A node whose `xPaddingBytes`
  pads XHTTP's response headers past 64 KiB is refused.
- An Xray or V2Ray node dialled over HTTPUpgrade can no longer crash the Xray extension by sending data in the same
  packet as its upgrade response: LibXray reads those bytes first. Both dialers also close a connection whose
  handshake fails, and give the TLS handshake 8 s, which had no limit.
- A WireGuard or AmneziaWG tunnel no longer keeps its node's address outside the tunnel. WireGuardKit's adapter
  excluded every peer's endpoint from the tunnel's routes, so any app's connection to that address left on the
  physical interface, from the device's own address: a node that answered a lookup with its own address took that
  connection out of the tunnel. A peer's `excludeIPs`, which only a configuration built in code carries, are still
  excluded.
- macOS split tunnelling keeps every app's lookups at a `DNSServerType` provider in the tunnel: the resolvers of every
  provider are never offered to `SplitTunnelProxyProvider`, which had relayed the system resolver's connections to
  them outside the tunnel, from the Mac's own address. A bypassing app's own connection to one of those addresses
  stays in the VPN too.

## 0.5.1 (2026-11-04)

### Fixed

- A Hysteria node's certificate pin (`HysteriaEndpoint.tlsPin`) is checked against the certificate whose key signs the
  handshake, the first of the chain, instead of against every certificate the node sends: a chain that carried the
  pinned certificate after another leaf was accepted, so a party on the network path could take the tunnel over.

## 0.5.0 (2026-11-04)

### Added

- A start's log lines name the node's network address (`sentnode…`): `TunnelManager.start(from:)`'s, with the node
  type and host, and each packet tunnel provider's, with the host. Both say "no node address" when the credentials
  carry none; the provider's also does when no `start(from:)` has stored one yet, as for a tunnel saved by an earlier
  version.

### Changed

- The app no longer links the WireGuard engine and its Go runtime, which started at every launch: `DVPNTunnel` and
  `DVPNWireGuardCore` take WireGuardKit's configuration types from the new target `WireGuardKitTypes`, which links no
  engine. `WireGuardKit` re-exports it, so an extension that imports `WireGuardKit` changes nothing; an app that
  imported `WireGuardKit` through `DVPNTunnel` imports `WireGuardKitTypes` instead.
- LibHysteria no longer writes a failed proxied connection's destination to standard error, and WireGuardKitGo no
  longer logs the stacks of all its goroutines when the process gets `SIGUSR2`.
- HevSocks5Tunnel no longer starts hev-task-system's stack-overflow detector, whose process-wide `SIGSEGV` and
  `SIGBUS` handlers ran in front of the Go engines' own and faulted on any thread but hev's.
- The Go engines (LibXray, LibHysteria, WireGuardKitGo) are built with Go 1.27.3 instead of 1.27.1, for its
  standard library's security fixes and two compiler fixes.
- LibXray is built from libXray v26.10.31 with Xray-core 26.10.31 instead of 26.9.9, and no longer leaves out
  Shadowsocks 2022, which is now Xray-core's own code instead of the GPL `sing-shadowsocks` (the tunnel layer still
  dials no Shadowsocks 2022 inbound).
- LibHysteria is built from Hysteria 2.13.0 instead of 2.12.2: its client is unchanged, and its QUIC library moves to
  quic-go 0.63.
- Through the Xray and Hysteria tunnels, a TCP connection that carries nothing either way is reset after 5 minutes
  instead of 1, Xray's own idle limit, so an SSH session without keepalives, a websocket that pings less than once a
  minute or a long poll survives a quiet minute. A UDP association still ends after a quiet minute.
- The Xray and Hysteria profiles no longer set `excludeLocalNetworks`. It takes effect only with `includeAllNetworks`
  or `enforceRoutes`, which the SDK sets on no profile, so local traffic stays outside the tunnel as before.
- `MirroredTransport` logs at the notice level, which the system keeps, instead of debug, when a request waits for the
  backend or a mirror that has started on it instead of handing the request over, and when it found no mirror to take
  over from a silent backend. The line about a started request says whether its body was sent with no answer yet, or
  its answer had begun.

### Fixed

- WireGuardKitGo's timers count the time the device slept, as its patched Go runtime intends. Up to 0.4.0 the build
  used the downloaded Go toolchain instead of the patched copy, so the patch never reached the engine.
- LibXray's VMess outbound no longer ends the request of an app that sends nothing for about 0.3 s plus the time to
  reach the node, such as a mail, FTP or database client waiting for the server's greeting: the node dropped what the
  app sent next and closed the connection. Xray-core's timeout reader now returns `buf.ErrReadTimeout` when its wait
  runs out, as its pipe reader does.
- A WireGuard or AmneziaWG start after an Xray or Hysteria one, from credentials that make the same configuration as
  the WireGuard tunnel's before, ran the proxy engine again: the profile kept pointing at its extension, so its last
  node ran, the start reported success, and a proxy tunnel still up was not stopped. The start now points the profile
  back at the WireGuard extension and stops the running tunnel first.
- In an app that declares no WireGuard extension, `TunnelManager` no longer stops the app when it first loads its
  tunnels, as `isActive()` does at launch. WireGuard and AmneziaWG credentials fail at `start(from:)` with
  `TunnelsServiceError.unsupportedProtocol`, like those of any engine the app does not declare, and
  `NETunnelProviderProtocol(tunnelConfiguration:)` returns nil there.
- A WireGuard or AmneziaWG node with an IPv6 address no longer fails to start with
  `TunnelsServiceError.addTunnelFailed`: `TunnelManager` writes its endpoint in brackets, as WireGuard's configuration
  format needs, and still refuses a host with characters a host name cannot hold.
- Credentials whose node address is neither an IP address nor a host name (letters, digits and hyphens in
  dot-separated labels, at most 253 characters) fail to decode with a `DecodingError`, so no such host reaches a log
  line or a tunnel's configuration.

## 0.4.0 (2026-10-28)

The `HevSocks5Tunnel` engine is new, hev-socks5-tunnel 2.19.3 (see *Fixed*); the other engines are those of 0.1.0.
The API changed: see *Changed*.

### Added

- `Server.address`: the node's address on the network (`sentnode…`), when the backend sends one.
- `RequestPayload.queryAndJSON`: a request's query items and a JSON body together.

### Changed

- `ConnectionCredentials` reads the WireGuard key, for WireGuard and AmneziaWG nodes, from the credentials answer's
  `connection_handshake.request.private_key`, and the top-level `private_key` only when the request has none. The
  top-level field is an older copy that the backend will stop sending. Up to 0.3.0 the SDK read only that field, so
  an app on 0.3.0 or older cannot start a WireGuard or AmneziaWG tunnel once it is gone (`emptyCredentials`): update
  to this version before then.
- `ConnectionAPIClient`'s `quickCredentials`, `countryCredentials` and `cityCredentials` take a list of node types, as
  `serverCredentials` does, instead of one or none, and send it as the lists do: in the `filter` query, comma-joined in
  the order given, with an empty JSON body. An empty list sends none, as `nil` did, and the backend then picks only
  WireGuard or V2Ray nodes. To update, pass `[nodeType]` for a node type and `[]` for `nil`.
- A disconnect or a server switch no longer waits for the provider to write its `ExtensionLogFile`, which takes about
  ten seconds on an iPhone. A provider now writes the file only after a failure: when its start fails, when its tunnel
  stops for a reason nobody asked for (a lost network, for instance), and when `TunnelManager` stops a start that
  timed out or never completed a WireGuard handshake. So a log exported after an ordinary disconnect holds no provider
  lines from that connection. A subclass of `ProxyPacketTunnelProvider` or `WireGuardPacketTunnelProvider` that
  overrides `handleAppMessage(_:)` passes the messages it does not handle to `super`.
- The split-tunnel proxy's warning about a flow with no physical interface no longer names the app; a private debug
  line, which the log file never holds, does.
- The API client logs under the host app's bundle identifier, like the tunnel layer, instead of `com.dvpnsdk`, so a
  log an app reads by its subsystem has the requests too.
- `MirroredTransport` logs one line per request at the notice level, which the system keeps: the method, the path,
  the status and the backend's error code or the failure, and the time it took. In this line and the transport's
  others, a path segment that is not a word (an ID an app put in the path) shows as "…".
- A fallback to a mirror is logged at the notice level instead of info.
- `SplitTunnelManager` says that its calls must not overlap or be cancelled: a call pauses inside, so a newer one made
  in that pause can be overtaken by it, and a cancelled one can start a proxy that is still stopping.
- A log line prints an error by the SDK's own words, or by the system's words with the error's domain and code, never
  whole: no line prints a file error's full path or a Swift error's values. `TunnelActivationError` and
  `SplitTunnelError` add a system error's domain and code to their description.
- `AmneziaWGParameterError` shows an invalid `HeaderProtectionKey` by its length.
- Values the SDK owns (a profile's name, timeouts, the tunnel interface) are logged public, so these lines no longer
  read `<private>`.
- A path segment of up to three characters shows in the log only when it is letters.
- Xray's own log is off; it wrote to standard output, which an extension discards.
- The split-tunnel proxy says whether apps are selected, not how many.

### Fixed

- A TCP connection through the Xray, V2Ray or Hysteria 2 tunnel ends about a second after the far side closes it,
  instead of a minute later. The `HevSocks5Tunnel` engine is now hev-socks5-tunnel 2.19.3 instead of 2.8.0, which
  passed such a close on to the app only when its 60-second `read-write-timeout` ran out, so an app that read until
  the server closed waited that minute. A connection on which nothing comes back for 60 seconds is still closed then,
  as before: so is one to a destination the node cannot reach, which the proxy accepts before the node dials.
- A request whose primary endpoint never answers goes on to a mirror again, within its timeout. Since 0.2.0 the
  request's deadline, as long as the primary's own timeout, cancelled the primary first, so no mirror was tried. Now a
  primary that has neither begun its answer nor taken the request's body within
  `BackendConfiguration.mirrorRequestTimeout` has a mirror looked up; once one is ready, a GET goes to the mirror too
  and the first answer wins, and a request with a body moves to the mirror. A request without a body that is not a GET
  stays with the primary, which may already be acting on it, and so does a request whose timeout is no longer than
  `mirrorRequestTimeout`.
- A preferred mirror that never answers gives the request back to the primary, within its timeout. Once
  `refreshEndpoint` found the primary down, or a mirror answered for it, requests went to a mirror and left it only
  when no mirror could be found at all, so a silent mirror, or a search for one that outlasted the request, failed
  every request until the next refresh, whether the primary answered or not. Now a mirror that has not started on the
  request within `mirrorRequestTimeout` hands it to the primary by the same rules the other way round, and the
  primary's success brings later requests back to it. A refresh that finds no mirror leaves requests with the primary.
- `SplitTunnelManager` reads its proxy configuration from the system at every call, so one removed in System
  Settings while the app runs is made again at the next call (macOS may ask to allow it again) instead of
  being started, which never connects. It still keeps the configuration it loaded last, so the system goes on
  posting its proxy's status changes.
- `TunnelManager.connectedNode()` returns the node on iOS and tvOS too: the tunnel providers recorded it on macOS only.
- A proxy engine's start reason, which the provider records for the app, and Xray's start error keep the SDK error's
  own words (its `description`) instead of "The operation couldn't be completed", which they read since the errors
  stopped being `LocalizedError`s.
- `WireGuardAdapter.start` builds without the "'weak' ownership of capture 'self'" warning that recent Swift
  compilers give in every app that builds the package.

### Security

- Xray's and Hysteria's start errors, which the provider logs and records for the app, show every credential the
  extension holds as "…" (Xray quotes a malformed VLESS or VMess ID whole).

## 0.3.0 (2026-10-13)

The engines are those of 0.1.0. The API changed: see *Changed* and *Removed*.

### Added

- `ExtensionLogFile`: each tunnel provider writes the lines the system kept of its own process to a file in the App
  Group when its tunnel stops or its start fails (`ExtensionLogFile.directory`, `urls()`), so an app can add the
  extensions' lines to a log it exports. Arguments logged as private stay `<private>`.

### Changed

- The errors (`TunnelsServiceError`, `TunnelActivationError`, `SplitTunnelError`, `XraySourceError`, `HysteriaError`,
  `XConfigurationError`, `AmneziaWGParameterError`, `TLSLeafProbe.Error`) are no longer `LocalizedError`s: the SDK writes no user text. Each describes itself for the log
  (`CustomStringConvertible`), and `TunnelsServiceError` and `TunnelActivationError` compare by case, a system error
  counting by its domain and code.
- `SplitTunnelSettings.Mode` is `CaseIterable`.
- Only the package sees what only it uses: `XraySourceStore.removeIfUnreadable()`, `HysteriaConfigurationStore`,
  `TunnelConfigDirectories.homeDirectory` and `SplitTunnelManager.isSupported` are `package`, and
  `XrayDocumentBuilder`'s tags are internal.

### Fixed

- After a start that failed or timed out, a refused save of the profile with on-demand off is tried once more and
  logged, instead of being dropped silently with on-demand left on.

### Removed

- `NetworkModel.current`, `NetworkModel.save()` and `TunnelConfigDirectories.network`: the proxy providers run with
  `NetworkModel.default`, the only value ever stored.

## 0.2.0 (2026-10-12)

The engines are those of 0.1.0.

### Added

- `TunnelManager.connectedNode()`: the address or host name of the node the running tunnel connects to, as the
  tunnel's provider recorded it, or nil while the tunnel is down.
- `TunnelManager.restart()` starts the tunnel again on the node it last used, with the DNS and obfuscation settings
  as they are now, without new credentials. With nothing stored to start from, it throws the new
  `TunnelsServiceError.noStoredConfiguration` and leaves the tunnel as it is.

### Fixed

- macOS split tunnelling: an app's helper processes follow the app. A flow whose signing identifier extends a selected
  app's with a dot (`com.example.app.helper`) counts as that app's.
- A request is tried when the network path requires a connection, such as an on-demand VPN coming up, instead of
  failing at once as offline.
- macOS: with split tunnelling on, Hysteria 2 connects. The split-tunnel proxy was offered the tunnel's own UDP flow to
  its node and declined it, which broke the socket. The tunnels now record their node, and the proxy leaves its
  addresses out of its rules.
- A request now ends within its own timeout across the primary and the mirrors. A primary that answered with a server
  error and a mirror that did not answer used to add up to minutes for one request, as each mirror attempt waited the
  full timeout. At the deadline the request ends with the primary's answer, or with a timeout.
- Xray and V2Ray connections go to the address the device looked up through its own DNS. The client used to hand the
  node each sniffed site name, so the node looked it up again with its own resolver and used that answer instead;
  sniffing now only chooses routes (`routeOnly`).

## 0.1.0

The first release: the DVPN SDK API client and the WireGuard/AmneziaWG, Xray and Hysteria 2 tunnels in one package,
with the engines as prebuilt release assets.
