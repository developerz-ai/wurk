# Getting Started

## Install

You need Ruby 3.2 or newer and a running Redis 7.0 or newer. Wurk connects to `redis://localhost:6379/0` unless `REDIS_URL` says otherwise.

```sh
bundle add wurk
```

`Sidekiq::Worker`, `Sidekiq::Job`, `Sidekiq::Batch`, `Sidekiq::Limiter`, `Sidekiq.configure_server`, and friends all resolve to Wurk. If you're coming from Sidekiq, see **[[Migrating from Sidekiq]]** for the one-line swap.

## Your first job

```ruby
# app/jobs/greet_job.rb
class GreetJob
  include Sidekiq::Job

  def perform(name)
    logger.info "Hello, #{name}!"
  end
end
```

```sh
bin/rails server                                        # the web server and the workers
bin/rails runner 'GreetJob.perform_async("world")'      # in a second terminal
```

`Hello, world!` shows up in the server's output. `GreetJob.perform_in(5.minutes, "later")` and `perform_at(1.hour.from_now, "later")` run it later.

## Run the workers

In development the workers start with `bin/rails server`. In production run them as their own process, `bundle exec wurkswarm` (or `bundle exec wurk` for a single process), and set `WURK_DISABLED=1` on the web process. Without Rails, point the runner at a file that loads your jobs: `bundle exec wurk -r ./app.rb`. See **[[Running and Deployment]]**.

## Mount the dashboard

```ruby
# config/routes.rb
mount Wurk::Engine => "/wurk"
```

The precompiled SPA ships inside the gem — consumers never run Node. See **[[The Dashboard]]** to gate it behind your app's auth.

## Configure

```ruby
# config/initializers/wurk.rb
Wurk.configure_server do |config|
  config.queues = %w[critical default low]   # first wins
  config.concurrency = 5                     # threads per process; keep `pool:` in database.yml at least this high
end
```

## Next steps

- **[[Periodic, Limiters and Batches]]** — cron, rate limiting, and batches.
- **[[Encryption]]** — encrypt sensitive job arguments.
- **[[Architecture]]** — how the swarm actually runs your jobs.
