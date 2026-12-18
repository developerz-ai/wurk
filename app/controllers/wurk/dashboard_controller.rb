# frozen_string_literal: true

require 'wurk/web/dashboard/shell'

module Wurk
  # Serves the SPA shell (Wurk::Web::Dashboard::Shell). Everything else is JSON
  # from ApiController.
  class DashboardController < ApplicationController
    # The SPA posts here when the visitor picks a language. It is a
    # token-less cookie-authenticated mutation, so the same-origin check
    # replaces Rails' authenticity token (as on the other dashboard writes).
    include SameOriginGuard

    def index
      render layout: false, html: ::Wurk::Web::Dashboard::Shell.new(request, asset_base: asset_base).html.html_safe
    end

    # Sidekiq §25.4: remember the choice in the session, then reload the page.
    # A tag outside the host's offered list is ignored rather than rejected:
    # the redirect is still non-error, and the shell keeps the locale already
    # negotiated for this session.
    def change_locale
      locale = params[:locale]
      session[:locale] = locale if ::Wurk::Web.config.offered_locales.include?(locale)
      redirect_to reload_page_target, status: :found
    end

    private

    # A browser that followed the redirect without a Referer (strict referrer
    # policy, or a direct POST) still lands back on the dashboard rather than
    # the host application's root.
    def reload_page_target
      referer = request.referer
      return referer if referer && ::URI.parse(referer).host == request.host

      "#{request.script_name}/"
    rescue ::URI::InvalidURIError
      "#{request.script_name}/"
    end

    # AssetMount sits in the host's stack, so its URL carries the host's own
    # prefix (RAILS_RELATIVE_URL_ROOT, or a proxy's SCRIPT_NAME), not the
    # engine mount: `/app/wurk` serves its assets from `/app/wurk-assets`.
    def asset_base
      "#{request.get_header('ORIGINAL_SCRIPT_NAME').to_s.chomp('/')}#{::Wurk::Web::AssetMount::PREFIX}"
    end
  end
end
