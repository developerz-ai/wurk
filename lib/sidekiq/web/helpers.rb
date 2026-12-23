# frozen_string_literal: true

# Drop-in require path (see lib/sidekiq.rb): `Sidekiq::WebHelpers`, which
# extensions mix into classes of their own (sidekiq-scheduler's job presenter).
require 'sidekiq/web'
