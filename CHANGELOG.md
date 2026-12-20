# Unreleased

- Fix a USR1 hot restart failure that could occur after a previous refork left an expired mold promotion deadline in shared memory. When reforking is available, `spawn_timeout` now also applies while the initial mold loads the application on cold boot.

# 0.19.1

- Close the monitor control socket read end and inherited sibling pipes in forked children.
- Authenticate the sender of control socket messages, and validate spawn and ready messages before acting on them.
- Seal `MemoryPage` memfds against resizing on Linux and use atomic slot accesses.
- Drop response headers and trailers with an invalid name or control characters in the value, and ignore custom status lines containing control characters.
- Match `Content-Length`, `Transfer-Encoding` and `Trailer` response headers case-insensitively when deciding whether to chunk the response.
- Reject requests with a duplicate or empty `Content-Length`, or with continuation lines on `Content-Length` or `Transfer-Encoding`.
- Parse the `Connection` request header as a comma-separated list.
- Only treat `X-Forwarded-Proto` as HTTPS when its first value is exactly `https`.
- Fix several memory safety issues in `HttpParser` when it is called in an unexpected state, re-entered from a callback, or given arguments of the wrong type.
- `HttpParser` no longer modifies the input buffer while parsing headers.
- `HttpParser#filter_body` now raises `ArgumentError` when `dst` and `src` are the same String.
- `HttpParser` instances can no longer be copied with `dup` or `clone`.
- Fix a use-after-free in `MemoryPage#[]=` when converting the value closes the page, and fix index and size overflows.
- `HttpResponse#httpdate` now returns a frozen String.
- Fix `Waiter#get_readers` reading the epoll file descriptor without the GVL.
- Open the `Flock` lock file read-only and without following symlinks after fork.
- Make `StreamInput#gets` linear in the size of the buffered data.

# 0.19.0

- Add `after_child_ready` hook.
- Fix the monitor using a full CPU core while it waits for workers during a graceful shutdown.
- Fix a second `QUIT` or `TERM` during a graceful shutdown making the monitor exit before pending or running workers.
- Fix `TTIN` during a graceful shutdown spawning new workers.
- Prevent `USR1` from restarting the monitor during a graceful shutdown.
- Honor shutdown signals while the server is starting.
- Fix `max_consecutive_spawn_errors` counting a timed out spawn twice.
- Preserve worker spawn deadlines when the mold starts workers.
- Fix the monitor raising `NoMethodError` when a mold exits before its `MoldReady` message is handled.
- Allow future versions to add optional trailing message fields during hot restarts.

# 0.18.4

- Avoid stale body source pointers when Ruby compacts strings.
- Fix non-ASCII request bytes on platforms where `char` is signed.

# 0.18.3

- [GHSA-gc8c-7rmr-hp64](https://github.com/Shopify/pitchfork/security/advisories/GHSA-gc8c-7rmr-hp64) Prevent header confusion: reject `Content_Length` and `Transfer_Encoding`, and ignore other headers with underscores in their names.
- [GHSA-pw9g-874p-x237](https://github.com/Shopify/pitchfork/security/advisories/GHSA-pw9g-874p-x237) Store request trailers separately in `pitchfork.request_trailers`.
- [GHSA-mr52-m5rh-frmq](https://github.com/Shopify/pitchfork/security/advisories/GHSA-mr52-m5rh-frmq) Fix CRLF injection in response trailers.
- Fix response headers with non-ASCII bytes raising `ArgumentError` (invalid UTF-8) or `Encoding::CompatibilityError` (values in different encodings). Header values are now checked and written as bytes.
- [GHSA-p9r3-wjcg-rwv5](https://github.com/Shopify/pitchfork/security/advisories/GHSA-p9r3-wjcg-rwv5) Fix chunked body parse errors that could disclose unread data.
- `RACK_ENV` now default to `"production"` instead of `"development"`.
- Fix workers surviving a soft timeout when the application swallows the `SystemExit` (e.g. Rails' `ActionDispatch::ShowExceptions`). The worker now exits once the response is written, and `after_request_complete` isn't called for that request.

# 0.18.2

- Fix after_request_complete getting nil env on parsing exceptions.
- Fix Rack 3.2 compatibility (`PATH_INFO` will now be `"*"` for `OPTIONS *`).
- Avoid double response on post-response exception.

# 0.18.1

- Handle potential Errno::EBADF raised by `IO#reopen` in `Pitchfork::Info.close_all_ios!`.

# 0.18.0

- Fix a regression introduced in `0.17.0` causing `before_worker_exit` to often not be called.
- Implemented the `max_consecutive_spawn_errors` configuration. Purely opt-in for now.
- Properly handle magic comments in `config.ru`.
- Execute `rack.response_finished` callbacks in reverse order of registration

# 0.17.0

- Improve `Pitchfork::Info#live_workers_count` to be more accurate.
- Refactor all server logs to be more consistent.
- Add `setpgid` configuration option. When `false`, child processes are not reassigned to their own process group.
  Necessary for initiating a debugging session in a child process (#148).
- Assume config file is located at `config/pitchfork.rb` if `-c` argument isn't provided.
- Remove `Pitchfork::Configurator#after_load` and `Pitchfork::Configurator#after_load=`, which have had no function since v0.1.0.
- Fix a race condition triggered by a shutdown happening concurrently with a new mold initialization.

# 0.16.0

- Use `exit!` for exiting the middle process when forking a new worker or mold.
  This skips `at_exit` and finalizer hooks, which shouldn't be needed.

# 0.15.0

- Encode pure ASCII strings in Rack env as UTF-8, as allowed by the rack spec.
  Other strings remain as ASCII-8BIT aka BINARY as required by the rack spec.
- Fix compatibility with Rack 3.1.
- Fix `rack.hijack` support.
- Support Rack 3 streaming bodies.
- Implement listen queues for fairer load balancing (optional).
- Assume C99 compatible compiler.
- Declare dependency on `logger` for Ruby 3.5 compatibility.

# 0.14.0

- Remove the dependency on `raindrops`.
- Add `X-Request-Id` header in the workers proctitle if present.
- Added experimental service workers.

# 0.13.0

- Fix compatibility with `--enable-frozen-string-literal` in preparation for Ruby 3.4.
- Extend timed out workers deadline after sending signals to avoid flooding.
- Fix compilation with Ruby 2.7 and older on macOS.

# 0.12.0

- Disable IO tracking on Rubies older than 3.2.3 to avoid running into https://bugs.ruby-lang.org/issues/19531.
  This Ruby bug can lead to memory corruption that cause VM crashes when calling various IO methods.
- Implement `rack.response_finished` (#97).
- Don't break the `rack.after_reply` callback chain if one callback raises (#97).

# 0.11.1

- Fix Ruby 3.4-dev compatibility.

# 0.11.0

- Drop invalid response headers.
- Enforce `spawn_timeout` for molds too.
- Gracefully shutdown the server if the mold appear to be corrupted (#79).
- Add more information in proctitle when forking a new sibbling.
- Add a `before_fork` callback called before forking new molds and new workers.

# 0.10.0

- Include requests count in workers proctitle.

# 0.9.0

- Implement `spawn_timeout` to protect against bugs causing workers to get stuck before they reach ready state.

# 0.8.0

- Add an `after_monitor_ready` callback, called in the monitor process at end of boot.
- Implement `Pitchfork.prevent_fork` for use in background threads that synchronize native locks with the GVL released.

# 0.7.0

- Set nicer `proctile` to better see the state of the process tree at a glance.
- Pass the last request env to `after_request_complete` callback.
- Fix the slow rollout of workers on a new generation.
- Expose `Pitchfork::Info.fork_safe?` and `Pitchfork::Info.no_longer_fork_safe!`.

# 0.6.0

- Expose `Pitchfork::Info.workers_count` and `.live_workers_count` to be consumed by application health checks.
- Implement `before_worker_exit` callback.
- Make each mold and worker a process group leader.
- Get rid of `Pitchfork::PrereadInput`.
- Add `Pitchfork.shutting_down?` to allow health check endpoints to fail sooner on graceful shutdowns.
- Treat `TERM` as graceful shutdown rather than quick shutdown.
- Implement `after_worker_hard_timeout` callback.

# 0.5.0

- Added a soft timeout in addition to the historical Unicorn hard timeout.
  On soft timeout, the `after_worker_timeout` callback is invoked.
- Implement `after_request_complete` callback.

# 0.4.1

- Avoid a Rack 3 deprecation warning.
- Fix handling on non-ASCII cookies.
- Log unknown process being reaped at INFO level.

# 0.4.0

- Preserve the current thread when reforking.

# 0.3.0

- Renamed `after_promotion` in `after_mold_fork`.
- Renamed `after_fork` in `after_worker_fork`.
- Backoff 10s after every mold spawning attempt.
- Spawn mold from workers instead of promoting workers (#42).

# 0.2.0

- Remove default middlewares.
- Refork indefinitely when `refork_after` is set, unless the last element is `false`.
- Remove `mold_selector`. The promotion logic has been moved inside workers (#38).
- Add the `after_promotion` callback.
- Removed the `before_fork` callback.
- Fork workers and molds with a clean stack to allow more generations. (#30)

# 0.1.2

- Improve Ruby 3.2 and Rack 3 compatibility.

# 0.1.1

- Fix `extconf.rb` to move the extension in the right place on gem install. (#18)

# 0.1.0

Initial release
