# frozen_string_literal: true

require_relative '../test_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'wurk/web/extension'

# An extension laid out the way sidekiq-scheduler is: a folder of
# `<root_dir>/assets/<name>` in `asset_paths:`, linked with the tag helpers, and
# view files holding UTF-8 text, one read by Wurk and one by the extension.
class WebExtensionAssetsTest < Wurk::Test::UnitCase
  LIB = File.expand_path('../../lib', __dir__)

  EXTENSION = <<~RUBY
    module AssetExt
      def self.registered(app)
        root = ROOT
        app.get('/page') { erb(:page) }
        app.get('/own-file') { erb(File.read(File.join(root, 'views/page.erb'))) }
        app.get('/printed') { erb('<%= style_tag "https://cdn.test/a.css" %><%= script_tag "assets-ext/js/app.js", defer: "" %>') }
      end
    end
  RUBY

  def setup
    super
    @root = Dir.mktmpdir('wurk-ext')
    write('views/page.erb', %(<% style_tag "assets-ext/css/app.css" %><p>caf\u00e9 <%= t('Hi') %></p>))
    write('locales/en.yml', "en:\n  Hi: h\u00e9llo\n")
    write('assets/assets-ext/css/app.css', 'p { color: red }')
    write('assets/assets-ext/js/app.js', '1')
    write('assets/assets-ext/private.txt', 'not in asset_paths')
  end

  def teardown
    FileUtils.remove_entry(@root)
  ensure
    super
  end

  # LANG=C is what a container without a locale runs with.
  def test_a_utf8_view_and_its_stylesheet_are_served_under_the_c_locale
    result = serve(<<~RUBY, 'LC_ALL' => 'C')
      %w[/page /own-file].to_h { |path| [path, get(path)] }
    RUBY

    %w[/page /own-file].each do |path|
      status, html = result.fetch(path)

      assert_equal 200, status, path
      assert_includes html, "<p>caf\u00e9 h\u00e9llo</p>", path
      assert_match(%r{\A<link [^>]*href="/dash/ext-assets/assets-ext/css/app\.css">}, html, path)
    end
  end

  def test_only_the_registered_folders_are_served
    result = serve(<<~'RUBY')
      %w[css/app.css js/app.js private.txt css/../private.txt css/none.css]
        .to_h { |file| [file, get("/ext-assets/assets-ext/#{file}")] }
    RUBY

    assert_equal [200, 'p { color: red }'], result.fetch('css/app.css')
    assert_equal [200, '1'], result.fetch('js/app.js')
    ['private.txt', 'css/../private.txt', 'css/none.css'].each do |file|
      assert_equal 404, result.fetch(file).first, file
    end
  end

  def test_tags_print_once_and_leave_other_hosts_alone
    status, html = serve('{ page: get("/printed") }').fetch('page')

    assert_equal 200, status
    assert_equal 1, html.scan('<link ').size
    assert_includes html, 'href="https://cdn.test/a.css"'
    assert_match(%r{<script [^>]*src="/dash/ext-assets/assets-ext/js/app\.js" defer=""></script>}, html)
  end

  def test_an_instance_of_the_web_class_is_the_same_app
    result = serve('{ page: get("/page", Sidekiq::Web.new), shared: get("/page") }')

    assert_equal result.fetch('shared').first, result.fetch('page').first
    assert_equal 200, result.fetch('page').first
  end

  def test_inside_the_engine_the_tag_uses_the_same_asset_route
    config = Wurk::Web.config
    extension = Module.new do
      def self.registered(app) = app.get('/page') { erb('<% style_tag "embedded/css/a.css" %>x') }
    end
    config.register_extension(extension, name: 'embedded', tab: 'E', index: 'page')
    _status, _headers, html = Wurk::Web::Extension::Renderer.call(
      name: 'embedded', method: 'GET', subpath: '/page', env: { 'rack.input' => StringIO.new }, mount: '/wurk'
    )

    assert_includes html, 'href="/wurk/ext-assets/embedded/css/a.css"'
    assert html.end_with?('>x')
  ensure
    config.extensions.reject! { |ext| ext[:name] == 'embedded' }
    config.tabs.delete('E')
  end

  # Without a root_dir there is no `assets/<name>` to look in: the folder itself is served.
  def test_a_relative_folder_without_a_root_dir_is_served_as_the_root
    write('plain/app.css', 'body{}')
    write('secret.txt', 'outside')
    found = serve(<<~RUBY)
      Dir.chdir(ROOT) do
        Wurk::Web.register(AssetExt, name: 'plain-ext', tab: 'Plain', index: 'page', asset_paths: ['plain'])
        ['app.css', '../secret.txt'].map { |file| Wurk::Web::Extension::Renderer.asset_file('plain-ext', file)&.first }
      end
    RUBY

    assert_equal [File.realpath(File.join(@root, 'plain/app.css')), nil], found
  end

  private

  def write(path, content)
    file = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, content)
  end

  # A process of its own: Rails may have booted in this one, and the standalone
  # app then hands these paths to the engine.
  def serve(expression, env = {})
    script = <<~RUBY
      # encoding: utf-8
      ROOT = ARGV.fetch(0)
      require 'wurk'
      require 'rack'
      require 'rack/mock'
      require 'json'
      #{EXTENSION}
      Wurk::Web.register(AssetExt, name: 'assets-ext', tab: 'Assets', index: 'page', root_dir: ROOT,
                                   asset_paths: %w[css js])
      def get(path, web = Sidekiq::Web)
        status, _headers, body = Rack::URLMap.new('/dash' => web).call(Rack::MockRequest.env_for("/dash\#{path}"))
        [status, body.to_enum(:each).to_a.join.dup.force_encoding('UTF-8')]
      end
      STDOUT.binmode.write(JSON.generate(#{expression}))
    RUBY
    env = { 'REDIS_URL' => Wurk::Test.redis_url, 'COVERAGE' => nil }.merge(env)
    out, err, status = Open3.capture3(env, ::RbConfig.ruby, '-I', LIB, '-e', script, @root, binmode: true)

    assert_predicate status, :success?, err
    JSON.parse(out.force_encoding('UTF-8'))
  end
end
