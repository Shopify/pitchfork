# Configuration

Most of Pitchfork configuration is directly inherited from Unicorn, however several
options have been removed, and a few added.

## Basic configurations

### `worker_processes`

```ruby
worker_processes 16
```

Sets the number of desired worker processes.
Each worker process will serve exactly one client at a time.

### `listen`

By default Pitchfork listens to port 8080.

```ruby
listen 2007
listen "/path/to/.pitchfork.sock", backlog: 64
listen 8080, tcp_nopush: true
```

Adds an address to the existing listener set. May be specified more
than once. The address may be an Integer port number for a TCP port, an
`IP_ADDRESS:PORT` for TCP listeners or a pathname for UNIX domain sockets.

```ruby
listen 3000 # listen to port 3000 on all TCP interfaces
listen "127.0.0.1:3000" # listen to port 3000 on the loopback interface
listen "/path/to/.pitchfork.sock" # listen on the given Unix domain socket
listen "[::1]:3000" # listen to port 3000 on the IPv6 loopback interface
```

When using Unix domain sockets, be sure:
1) the path matches the one used by nginx
2) to use the same filesystem namespace as the nginx process

For systemd users using PrivateTmp=true (for either nginx or pitchfork),
this means Unix domain sockets must not be placed in /tmp

The following options may be specified (but are generally not needed):

- `backlog: number of clients`

  This is the backlog of the listen() syscall.

  Some operating systems allow negative values here to specify the
  maximum allowable value.  In most cases, this number is only
  recommendation and there are other OS-specific tunables and
  variables that can affect this number.  See the listen(2)
  syscall documentation of your OS for the exact semantics of
  this.

  If you are running pitchfork on multiple machines, lowering this number
  can help your load balancer detect when a machine is overloaded
  and give requests to a different machine.

  Default: `1024`

  Note: if the `queue` option is used, each queue gets an equal share of the
  total `backlog`. e.g. `backlog: 1028, queues: 8` create `8` sockets with a
  backlog of `128`.

  Note: with the Linux kernel, the net.core.somaxconn sysctl defaults
  to 128, capping this value to 128.  Raising the sysctl allows a
  larger backlog (which may not be desirable with multiple,
  load-balanced machines).

- `rcvbuf: bytes, sndbuf: bytes`

  Maximum receive and send buffer sizes (in bytes) of sockets.

  These correspond to the SO_RCVBUF and SO_SNDBUF settings which
  can be set via the setsockopt(2) syscall.  Some kernels
  (e.g. Linux 2.4+) have intelligent auto-tuning mechanisms and
  there is no need (and it is sometimes detrimental) to specify them.

  See the socket API documentation of your operating system
  to determine the exact semantics of these settings and
  other operating system-specific knobs where they can be
  specified.

  Defaults: operating system defaults

- `tcp_nodelay: false`

  Enables Nagle's algorithm on TCP sockets if +false+.

  Default: +true+ (Nagle's algorithm disabled)

  Setting this to +false+ can help in situation where the network between
  pitchfork and the reverse proxy may be congested. In most case it's not
  necessary.

  This has no effect on UNIX sockets.

- `tcp_nopush: true or false`

  Enables/disables TCP_CORK in Linux or TCP_NOPUSH in FreeBSD

  This prevents partial TCP frames from being sent out and reduces
  wakeups in nginx if it is on a different machine.
  Since pitchfork is only designed for applications that send the response body
  quickly without keepalive, sockets will always be flushed on close to prevent delays.

  This has no effect on UNIX sockets.

  Default: `false` (disabled)

- `ipv6only: true or false`

  This option makes IPv6-capable TCP listeners IPv6-only and unable
  to receive IPv4 queries on dual-stack systems.
  A separate IPv4-only listener is required if this is true.

  Enabling this option for the IPv6-only listener and having a
  separate IPv4 listener is recommended if you wish to support IPv6
  on the same TCP port.  Otherwise, the value of `env["REMOTE_ADDR"]`
  will appear as an ugly IPv4-mapped-IPv6 address for IPv4 clients
  (e.g `:ffff:10.0.0.1` instead of just `10.0.0.1`).

  Default: Operating-system dependent

- `reuseport: true or false`

  This enables multiple, independently-started pitchfork instances to
  bind to the same port (as long as all the processes enable this).

  This option must be used when pitchfork first binds the listen socket.

  Note: there is a chance of connections being dropped if
  one of the pitchfork instances is stopped while using this.

  This is supported on *BSD systems and Linux 3.9 or later.

  ref: https://lwn.net/Articles/542629/

  Default: `false` (unset)

- `queues: Integer`

  Create multiple server sockets (using `reuseport`) and split them
  between workers to ensure fairer load balancing.

  Linux's `epoll+accept` queue is fundamentally LIFO (see a good writeup at
  https://blog.cloudflare.com/the-sad-state-of-linux-socket-balancing/).

  Because of this, the workers with the lowest PID will accept
  disproportionally more requests than workers with higher PID.
  It generally isn't a problem, especially when reforking is enabled, but for
  applications that are routinely over provisioned, it may be desirable to
  ensure all workers at least get some incoming requests so they can warm up.

  Creating more than one queue allow to restrict which worker can process
  a given incomming request, hence making the load balancing fairer.

  However it is to be used with care, because if the queueing is made too
  granular, this may cause pockets of request queueing.

  Default: `1` (unset)

- `queues_per_worker: Integer`

  Controls how many queues each worker is assigned.

  Default: `queues - 1`.

- `umask: mode`

  Sets the file mode creation mask for UNIX sockets.
  If specified, this is usually in octal notation.

  Typically UNIX domain sockets are created with more liberal
  file permissions than the rest of the application.
  By default, we create UNIX domain sockets to be readable and writable by
  all local users to give them the same accessibility as locally-bound TCP listeners.

  This has no effect on TCP listeners.

  Default: `0000` (world-read/writable)

- `tcp_defer_accept: Integer`

  Defer `accept()` until data is ready (Linux-only)

  For Linux 2.6.32 and later, this is the number of retransmits to
  defer an `accept()` for if no data arrives, but the client will
  eventually be accepted after the specified number of retransmits
  regardless of whether data is ready.

  For Linux before 2.6.32, this is a boolean option, and
  accepts are _always_ deferred indefinitely if no data arrives.

  Specifying `true` is synonymous for the default value(s) below,
  and `false` or `nil` is synonymous for a value of zero.

  A value of `1` is a good optimization for local networks and trusted clients.
  There is no good reason to ever disable this with a +zero+ value with pitchfork.

  Default: `1`


### `poller`

Pitchfork can use different methods to poll for incomming requests.

When available the default is to use `epoll` with the `EPOLLEXCLUSIVE` flags.
`EPOLLEXCLUSIVE` solves the thundering herd problem, reducing CPU usage a litte bit,
however it has the downside of behaving like a LIFO queue (see https://blog.cloudflare.com/the-sad-state-of-linux-socket-balancing/),
resulting in most requests being handled by older workers, which is somewhat desirable when reforking is enabled,
but can be problematic when not using reforking and using hot restarts as traffic can
very suddenly shift from very warm workers to new very cold workers, causing latency spikes.

In such environment it may be more desirable to use either `select` or raw `epoll`, which have a
bit more overhead but produce a more even distribution of requests between workers allowing them
to warm up more progressively. We've found that the better polling in such setup is `select`.

Valid values: `:epoll_exclusive`, `:epoll`, `:select`
Default: `:epoll_exclusive`.

### `setpgid`

When enabled, child processes will be made into a group leader with a pgid matching
their pid. The child process will no longer be in the foreground process group of
its control terminal.

This can break debugging sessions and interactive terminals inside the worker
processes. Set it to `false` if you need to activate a debugging session or read from
`STDIN` inside a worker process.

Default: `true` (enabled)

### `timeout`

```ruby
timeout 10, cleanup: 3
```

Sets the timeout for worker processes to a number of seconds.

Note that Pitchfork has two layers of timeout.

A first "soft" timeout will invoke the `after_worker_timeout` from
within the worker (but from a background thread) and then call `exit`
to terminate the worker cleanly.

Ruby delivers the resulting `SystemExit` to the thread serving the
request. If the application rescues it and returns a response anyway, as
Rails does in production, where `ActionDispatch::ShowExceptions` renders
an error page, the response is written, then the worker logs that the
`SystemExit` was swallowed and exits without calling
`after_request_complete`.

The second "hard" timeout, is the sum of `timeout` and `cleanup`.
Workers taking longer than this time period to be ready to handle a new
request will be forcibly killed (via `SIGKILL`).

Neither of these timeout mechanisms should be routinely relied on, and should
instead be considered as a last line of defense in case you application
is impacted by bugs causing unexpectedly slow response time, or fully stuck
processes.

If some of the application endpoints require an unreasonably large timeout,
rather than to increase the global application timeout, it is possible to
adjust it on a per request basis via the rack request environment:

```ruby
class MyMiddleware
  def call(env)
    if slow_endpoint?(env)
      # Give 10 more seconds
      env["pitchfork.timeout"]&.extend_deadline(10)
    end
    @app.call(env)
  end
end
```

Make sure to read the guide on [application timeouts](Application_Timeouts.md).

This configuration defaults to a (too) generous 20 seconds for the soft timeout
and an extra 2 seconds for the hard timeout. It is highly recommended to set a
stricter one based on your application profile.

Due the low-complexity, low-overhead implementation, timeouts of less
than 3.0 seconds can be considered inaccurate and unsafe.

For running Pitchfork behind nginx, it is recommended to set
"fail_timeout=0" in your nginx configuration like this
to have nginx always retry backends that may have had workers
exit or be SIGKILL-ed due to timeouts.

```
   upstream pitchfork_backend {
     # for UNIX domain socket setups:
     server unix:/path/to/.pitchfork.sock fail_timeout=0;

     # for TCP setups
     server 192.168.0.7:8080 fail_timeout=0;
     server 192.168.0.8:8080 fail_timeout=0;
     server 192.168.0.9:8080 fail_timeout=0;
   }
```

See https://nginx.org/en/docs/http/ngx_http_upstream_module.html
for more details on nginx upstream configuration.

### `spawn_timeout`

```ruby
spawn_timeout 5
```

Sets the timeout for a newly spawned worker or mold to be ready after being spawned.

This timeout is a safeguard against various low-level fork safety bugs that could cause
a process to dead-lock.

The default of `10` seconds is quite generous and likely doesn't need to be adjusted.

### `logger`

```ruby
logger Logger.new("path/to/logs")
```

Replace the default logger by the provided one.
The passed logger must respond to the standard Ruby Logger interface.
The default Logger will log its output to STDERR.

## Callbacks

Pitchfork provides several callbacks hooks around the lifecycle of workers.
It is often necessary to use these callbacks to close inherited connection after fork.

Note that when reforking is available, the Pitchfork monitor process won't load your application
at all. As such for hooks executed in the monitor, you may need to explicitly load the parts of your
application that are used in hooks.

Pitchfork also doesn't attempt to rescue hook errors. Raising from a worker hook will crash the worker,
and raising from a monitor hook will bring the whole cluster down.

### `after_monitor_ready`

Called by the monitor process after it's done booting the application and
spawning the original workers.

```ruby
after_monitor_ready do |server|
  server.logger.info("monitor pid=#{Process.pid} ready")
end
```

### `before_fork`

Called by the mold before forking new workers, and by workers before they spawn a new mold.

```ruby
before_fork do |server|
  server.logger.info("About to fork, closing connections!")
end
```

### `after_mold_fork`

```ruby
after_mold_fork do |server, mold|
  Database.disconnect!

  # Ruby < 3.3
  3.times { GC.start } # promote surviving objects to oldgen
  GC.compact

  # Ruby >= 3.3
  Process.warmup
end
```

Called in the context of the mold after it has been spawned.

Its usage is similar to a `before_fork` callback found on other servers
but it is called once on promotion rather than before forking each worker.

For most protocols connections can be closed after fork, but some
stateful protocols require to close connections before fork.

That is the case for instance of many SQL databases protocols.

This is also the callback in which memory optimizations, such as
heap compaction should be done.

This callback is also a good place to check for potential corruption
issues caused by forking. If you detect something wrong, you can
call `Process.exit`, and this mold won't be used, another one will be
spawned later. e.g. you can check `Socket.getaddrinfo` still works, etc.


### `after_child_ready`

Called by the monitor process when a worker, service or mold reports
ready. Outdated molds discarded by the monitor don't trigger it.

```ruby
after_child_ready do |server, child|
  server.logger.info("#{child.to_log} ready")
end
```

### `after_worker_fork`

```ruby
after_worker_fork do |server, worker|
  NetworkClient.reconnect!
  BackgroundThread.restart!
end
```

Called in the worker after forking. Generally used to close inherited connections
or to restart backgrounds threads for libraries that don't do it automatically.

### `after_worker_ready`

Called by a worker process after it has been fully loaded, directly before it
starts responding to requests:

```ruby
after_worker_ready do |server, worker|
  server.logger.info("worker #{worker.nr} ready")
end
```

### `after_worker_timeout`

Called by the worker process when the request timeout is elapsed:

```ruby
after_worker_timeout do |server, worker, timeout_info|
  timeout_info.copy_thread_variables!
  timeout_info.thread.kill
  server.logger.error("Request timed out: #{timeout_info.rack_env.inspect}")
  $stderr.puts timeout_info.thread.backtrace
end
```

Note that this callback is invoked from a different thread. You can access the
main thread via `timeout_info.thread`, as well as the rack environment via `timeout_info.rack_env`.

If you need to invoke cleanup code that rely on thread local state, you can copy
that state with `timeout_info.copy_thread_variables!`, but it's best avoided as the
thread local state could contain thread unsafe objects.

Also note that at this stage, the thread is still alive, if your callback does
substantial work, you may want to kill the thread.

After the callback is executed, `before_worker_exit` is called from the
same thread, and the worker exits with status `0`. See [`timeout`](#timeout)
for what happens when the application rescues the resulting `SystemExit`.

It is recommended not to do slow operations in this callback, but if you
really have to, make sure to configure the `cleanup` timeout so that the
callback has time to complete before the "hard" timeout triggers.
`cleanup` also has to cover `before_worker_exit`, the rest of the request
and any `at_exit` hooks, since a worker still running at the "hard"
timeout is killed with `SIGKILL`.
By default the cleanup timeout is 2 seconds.

### `after_worker_hard_timeout`

Called in the monitor process when a worker hard timeout is elapsed:

```ruby
after_worker_hard_timeout do |server, worker|
  $stderr.puts "Worker hard timeout, pid=#{worker.pid}"
end
```

Once the callback complete, the worker will be signaled with `SIGKILL`.

This callback being called is an indication that something is preventing the
soft timeout from working.

### `before_worker_exit`

Called in the worker process before it is shut down.

On a soft timeout it is called from the timeout thread, right after
`after_worker_timeout`, while the request may still be running.

```ruby
before_worker_exit do |server, worker|
  server.logger.info("#{worker.to_log} shuts down after #{worker.requests_count} requests")
end
```

### `after_worker_exit`

Called in the monitor process after a worker exits.

```ruby
after_worker_exit do |server, worker, status|
  # status is a Process::Status instance for the exited worker process
  unless status.success?
    server.logger.error("worker process failure: #{status.inspect}")
  end
end
```

### `after_request_complete`

Called in the worker processes after a request has completed.

Can be used for out of band work, or to exit unhealthy workers.

It isn't called for a request that hit the soft timeout, since the worker
exits instead.

```ruby
after_request_complete do |server, worker, env|
  if something_wrong?
    exit
  end
end
```

### `before_service_worker_ready` (experimental)

Experimental and may change at any point.

If defined, Pitchfork will spawn one extra worker, called a service worker
which doesn't accept incoming requests, but allows to perform service tasks
such as warming node local caches or emitting metrics.

Service workers are never promoted to molds, so it is safe to use threads and
other fork unsafe APIs.

This callback MUST not block. It should start one or multiple background threads
to perform tasks at regular intervals.

```ruby
before_service_worker_ready do |server, service_worker|
  Thread.new do
    loop do
      MyApp.emit_utilization_metrics
      sleep 1
    end
  end
end
```

### `before_service_worker_exit` (experimental)

Experimental and may change at any point.

Optional.

Called whenever the service worker is exiting. This allow to do a clean shutdown.

## Reforking

### `refork_after`

```ruby
refork_after [50, 100, 1000]
```

Sets a number of requests threshold for triggering an automatic refork.
The limit is per-worker, for instance with `refork_after [50]` a refork is triggered
once at least one worker processed `50` requests.

Each element is a limit for the next generation. On the example above a new generation
is triggered when a worker has processed 50 requests, then the second generation when
a worker from the new generation processed an additional 100 requests and finally after *every*
1000 requests.

If you don't want unlimited reforking, you can set `false` as the last element of the array:

```ruby
refork_after [50, 100, 1000, false]
```

Generally speaking Copy-on-Write efficiency tend to degrade fast during the early requests,
and then less and less frequently.

As such you likely want to refork exponentially less and less over time.

By default automatic reforking isn't enabled.

Make sure to read the [fork safety guide](FORK_SAFETY.md) before enabling reforking.

### `refork_max_unavailable`

```ruby
refork_max_unavailable 5
```

Sets the number of workers than can be restarted at a given time.

When a new generation is created, workers from the old generation are rolled out progressively
and replaced by fresh workers from the new generation.

For instance `refork_max_unavailable 5` means 5 workers may be unavailable during the rollout phase.

The default is `(workers_processes * 0.1).ceil`, or `10%` rounded up.

### `retire_idle_mold_after`

```ruby
retire_idle_mold_after 60
```

Terminates the mold once all workers have been up to date and ready for the given number of seconds.

As workers handle requests they stop sharing some of their memory with the mold, so an idle mold ends up
holding memory that nothing else uses. Retiring it gives that memory back to the system.

If a mold is needed later, for instance because a worker exited, one of the remaining workers is promoted.
This has a few consequences:

- Replacing a worker takes longer, because the new mold has to run `after_mold_fork` first.
- The promotion starts a new generation, so all the other workers are progressively replaced too.
- If no remaining worker is fork safe, missing workers can't be replaced.
- If all the workers exit at once, there is nothing left to promote and the server shuts down.

It is best suited to applications that rarely lose workers outside of reforks.

The default is `nil`, which means the mold is kept alive. It has no effect if reforking isn't available.

Make sure to read the [fork safety guide](FORK_SAFETY.md) before enabling this setting.

### `max_consecutive_spawn_errors`

```ruby
max_consecutive_spawn_errors 5
```

Sets the number of consecutive failures of spawning new workers that trigger a shutdown.

Whenever a newly spawned worker fail to acheive readiness, either because it crashes or because
it times out before becoming ready, a counter is incremented. Whenever a worker successfully
reach readiness, the counter is reset.

This can be useful to better handle issues with slow or broken `after_worker_fork` callbacks.

The default is `nil`, which means the behavior is disabled.

## Rack Features

### `early_hints`

Sets whether to enable the proposed early hints Rack API. Defaults to `false`.

If enabled, Rails 5.2+ will automatically send a 103 Early Hint for all the `javascript_include_tag` and `stylesheet_link_tag`
in your response. See: https://api.rubyonrails.org/v5.2/classes/ActionDispatch/Request.html#method-i-send_early_hints
See also https://tools.ietf.org/html/rfc8297

## Advanced Tuning Configurations

Make sure to read the tuning guide before tweaking any of these.
Also note that most of these options are inherited from Unicorn, so
most guides on how to tune Unicorn likely apply here.

### `rewindable_input`

Toggles making `env["rack.input"]` rewindable.
Disabling rewindability can improve performance by lowering I/O and memory usage for applications that accept uploads.
Keep in mind that the Rack 1.x spec requires `env["rack.input"]` to be rewindable, but the Rack 2.x spec does not.

`rewindable_input` defaults to `true` for compatibility.
Setting it to `false` may be safe for applications and frameworks developed for Rack 2.x and later.

### `client_body_buffer_size`

The maximum size in bytes to buffer in memory before resorting to a temporary file.
Default is `112` kilobytes.
This option has no effect if `rewindable_input` is set to `false`.

### `check_client_connection`

When enabled, pitchfork will check the client connection by writing
the beginning of the HTTP headers before calling the application.

This will prevent calling the application for clients who have
disconnected while their connection was queued.

This only affects clients connecting over Unix domain sockets
and TCP via loopback (`127.*.*.*`).
It is unlikely to detect disconnects if the client is on a remote host (even on a fast LAN).

This option cannot be used in conjunction with `tcp_nopush`.
