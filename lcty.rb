#!/usr/bin/env ruby
# frozen_string_literal: true

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# lcty-rb: static file server + JSON document store.
# Targets Ruby 4.0 with the libraries of the Gemfile, and keeps to Ruby 2.6 so macOS's /usr/bin/ruby still runs it.
# Never talks to the chat model (LCTYSP-0001); it starts a llama-server of its own for the embedding model of semantic
# search (LCTYSP-0019).
#
#   bundle exec ruby lcty.rb                         # => http://127.0.0.1:45280, or the next free port up to 45379
#   LCTY_PORT=8080 bundle exec ruby lcty.rb          # => http://127.0.0.1:8080 (that port only; PORT if unset)
#   bundle exec ruby lcty.rb --bind-ip=127.0.0.1 --bind-ip=192.168.1.10   # => both addresses, at one port
#   bundle exec ruby lcty.rb --base-url=/lcty/       # => the site under /lcty/
#   bundle exec ruby lcty.rb --help                  # => every option
#
# The port is an environment variable only (LCTY_PORT, else PORT), and LCTY_DATA_DIR says where the data directory is.
# The options can also be written one per line in server_settings.txt of the data directory; LCTY_BIND_IP, LCTY_BASE_URL
# and LCTY_ALLOWED_ORIGIN override the file, and the command line overrides both (LCTYSP-0010).
#
# Start it in the root of the repository: the files of the site are found from the working directory (public/…). This
# file only wires the servlets together; the code lives in lib/ (lib/servlets.rb for the site, lib/v1/ for the API,
# LCTYSP-0005).

# Without LANG the default is US-ASCII, so fix it first (LCTYSP-0001).
Encoding.default_external = Encoding::UTF_8

require 'fileutils'
require 'securerandom'
require 'webrick'
begin
  require_relative 'lib/config'
rescue Chatty::SettingsError => e # a server_settings.txt or an environment variable that cannot be used (LCTYSP-0010)
  abort "lcty-rb: #{e.message}"
end
require_relative 'lib/store'
require_relative 'lib/v1/servlet'
require_relative 'lib/servlets'
require_relative 'lib/rpc/servlet'
require_relative 'lib/embedding'
require_relative 'lib/request_guard'
require_relative 'lib/secure_server'

module Lcty
  # The path the site is served under (Chatty.base_url: --base-url or LCTY_BASE_URL), starting and ending with "/"
  # ("/" when it is unset or empty)
  def self.base_url
    "/#{Chatty.base_url.to_s.delete_prefix('/').delete_suffix('/')}/".squeeze('/')
  end

  # The files of /lcty.v1/ (LCTYSP-0005): each under its own name, which the pages and the scripts load, and the names
  # of version 1 that conversation files and tag files load next to themselves (C and T redirect them here)
  LCTY_V1_FILES = {
    'lcty.v1.cjs' => 'public/lcty.v1/lcty.v1.cjs',
    'lcty.v1.lang-ja.cjs' => 'public/lcty.v1/lcty.v1.lang-ja.cjs',
    'lcty.v1.css' => 'public/lcty.v1/lcty.v1.css',
    'lcty.v1.async.mjs' => 'public/lcty.v1/lcty.v1.async.mjs',
    'lcty.v1.c.worker.cjs' => 'public/lcty.v1/lcty.v1.c.worker.cjs',
    'lcty.v1.t.worker.cjs' => 'public/lcty.v1/lcty.v1.t.worker.cjs',
    'lcty.v1.js' => 'public/lcty.v1/lcty.v1.cjs',
    'lcty.v1.lang-ja.js' => 'public/lcty.v1/lcty.v1.lang-ja.cjs',
    'lcty.v1.module.js' => 'public/lcty.v1/lcty.v1.async.mjs'
  }.freeze

  # The module entries of the pages, served as they are: the browser imports the modules of public/js/ they import
  # (../js/…) over HTTP. A file opened directly (file://) runs no module, so nothing is bundled.
  ENTRIES = %w[c/index.js t/index.js t/tag-file.js].freeze

  # What a file opened directly (offline) reads next to itself, copied into every data directory that holds HTML at
  # startup, under the names it loads (LCTYSP-0010): a backup of the data keeps them together with the files
  OFFLINE_FILES = {
    'lcty.v1.js' => 'public/lcty.v1/lcty.v1.cjs',
    'lcty.v1.css' => 'public/lcty.v1/lcty.v1.css'
  }.freeze
  OFFLINE_DIRS = [Chatty::DATA_DIR, Chatty::CONV_DIR, Chatty::TAG_DIR].freeze

  # Copy OFFLINE_FILES into OFFLINE_DIRS, each by an atomic replace and only when its bytes changed. Other files there
  # (copies an older server made, …) are left as they are: they belong to the user.
  def self.publish_offline
    OFFLINE_FILES.each do |name, path_from_pwd|
      body = File.binread(path_from_pwd)
      OFFLINE_DIRS.each do |dir|
        path = File.join(dir, name)
        next if File.exist?(path) && File.binread(path) == body
        FileUtils.mkdir_p(dir)
        tmp = "#{path}.tmp-#{Process.pid}-#{SecureRandom.hex(4)}"
        File.binwrite(tmp, body)
        File.rename(tmp, path)
      end
    end
  end

  # Mount every servlet of the site on server, under base (the base URL)
  def self.mount_all(server, base = base_url)
    repair_index = -> { Rpc::HUB.read { Rpc::ConvStore.repair_pending_index } }
    server.mount "#{base}v1", Chatty::V1::Servlet, repair_index
    server.mount "#{base}v1/rpc", Rpc::Servlet # prototype (JSON-RPC 2.0 over WebSocket or POST)
    server.mount "#{base}c", Servlets::C, Chatty::CONV_DIR
    server.mount "#{base}t", Servlets::T, Chatty::TAG_DIR
    LCTY_V1_FILES.each { |name, path| server.mount "#{base}lcty.v1/#{name}", Servlets::StaticFileServlet, path }
    server.mount_proc("#{base}lcty.v1") { raise WEBrick::HTTPStatus::NotFound } # nothing else is under /lcty.v1/
    ENTRIES.each { |entry| server.mount "#{base}#{entry}", Servlets::StaticFileServlet, "public/#{entry}" }
    server.mount base, Servlets::PublicDirectoryServlet, 'public'
    server
  end

  # No port to listen on: the one asked for is taken, or every one tried is
  class PortError < StandardError; end

  # WEBrick's log at WARN, without the line WEBrick writes for every 401: a browser's first request carries no
  # credentials and is answered with the challenge, so it would come with every page opened. A refused user is logged
  # by lib/basic_auth.rb.
  class Log < WEBrick::Log
    QUIET = 'WEBrick::HTTPStatus::Unauthorized'

    def initialize(io = $stderr)
      super(io, WEBrick::Log::WARN)
    end

    def error(msg)
      super unless msg.to_s == QUIET
    end
  end

  # A WEBrick server listening on every address of ips (Chatty.bind_ips) at one port: the port asked for (LCTY_PORT or
  # PORT), or else the first one of ports, in order, that is free on every address (LCTYSP-0010); Chatty.port is set
  # to it. A port asked for that is taken is not replaced by another: the pages, bookmarks and allowed origins name it.
  # Raises PortError when there is none, and at once for an address that is not one of this machine. auth (basic_auth)
  # checks every request before any servlet sees it, the WebSocket of /v1/rpc included.
  def self.listen(asked = Chatty::PORT, ports = Chatty::PORTS_TRIED, ips = Chatty.bind_ips, auth: nil)
    (asked ? [asked] : ports).each do |port|
      config = {
        DoNotListen: true, # every address is listened on below, at the same port
        Port: port,
        MimeTypes: Servlets::MIME_TYPES,
        Logger: Log.new,
        AccessLog: [],
        DoNotReverseLookup: true,
        LctyBase: base_url # the headers of the user's data (lib/secure_server.rb)
      }
      # Every connection is closed once its response is sent (Connection: close): WEBrick serves 100 connections at a
      # time and waits up to 30 seconds for the next request on an idle one, while a browser may keep one it no longer
      # uses (Firefox keeps those of a closed window), so idle ones would fill the server. A request without valid
      # credentials is answered 401 with a Basic challenge (raised as a status). Before that, the request guard checks its
      # Host, its origin and its body (LCTYSP-0016)
      guard = Chatty::RequestGuard.new(base: base_url, origins: -> { Rpc.allowed_origins },
                                       listen: -> { [ips, Chatty.port] }, logger: Log.new)
      config[:RequestCallback] = lambda do |req, res|
        res.keep_alive = false
        guard.check(req, res)
        auth&.authenticate(req, res)
      end
      server = Chatty::SecureServer.new(config) # every response with the protective headers (LCTYSP-0016)
      begin
        ips.each do |ip|
          server.listen(ip, port)
        rescue Errno::EADDRNOTAVAIL
          raise PortError, "cannot listen on #{ip}: it is not an address of this machine (--bind-ip)"
        end
      rescue StandardError
        server.listeners.each(&:close) # a port taken on one address is tried on none of them
        raise
      end
      Chatty.port = port
      return server
    rescue Errno::EADDRINUSE
      raise PortError, "the port #{port} (LCTY_PORT or PORT) is in use" if asked
    end
    raise PortError, "no free port from #{ports.first} to #{ports.last} (set one with LCTY_PORT or PORT)"
  end

  # Basic authentication with the users of --basic-auth (Chatty.basic_users, lib/basic_auth.rb), or nil when there is
  # none: then no request needs credentials (LCTYSP-0010). The .htdigest of an older version raises
  # Chatty::SettingsError: its users are not read any more, and the server must not start without the protection that
  # file gave it. fail_delay is the seconds a refusal waits (lib/basic_auth.rb).
  def self.basic_auth(users = Chatty.basic_users, htdigest: Chatty::HTDIGEST_PATH, logger: Log.new, fail_delay: 1.0)
    if File.exist?(htdigest)
      raise Chatty::SettingsError, "#{htdigest}: Digest authentication is gone; give the users with --basic-auth " \
                                   'in server_settings.txt (tools/hash_password.rb prints them), then remove it'
    end
    return nil if users.empty?

    require_relative 'lib/basic_auth'
    Chatty::BasicAuth.new(users, logger: logger, realm: base_url, fail_delay: fail_delay)
  end

  # Stop server: it accepts nothing more, then every /v1/rpc connection is closed (Rpc::HUB.close_all), since WEBrick
  # waits for the thread of every request and a page left open would otherwise keep the server running (LCTYSP-0012)
  def self.stop(server)
    server.shutdown
    Rpc::HUB.close_all
  end

  def self.run
    Chatty.open_data
    Rpc.index = Chatty::INDEX # c_recordcount of /v1/rpc lives in _index.sqlite with every other cache
    Rpc.tags = Chatty::TAGS # the tags the index records with the rounds /v1/rpc writes
    Rpc.c_store = Chatty::C_STORE # c.stats.put and c.stats.list
    Rpc.tag_files = Chatty::TAG_FILES # t.list, t.replace and t.memory.add
    # Changes through the HTTP API (the tags of a conversation, deleting one) are announced over /v1/rpc too
    Chatty.committer = ->(method, &block) { Rpc::HUB.commit(nil, method, &block) }
    Rpc::ConvStore.fill_record_counts
    publish_offline
    s = begin
      auth = basic_auth
      listen(auth: auth)
    rescue PortError, Chatty::SettingsError => e
      abort "lcty-rb: #{e.message}"
    end
    mount_all(s)
    # The vector pair and the embedding server of semantic search (LCTYSP-0019): started without waiting for it, and
    # its changes announced to the pages over /v1/rpc
    Chatty::Embedding.notifier = ->(method, params) { Rpc::HUB.broadcast(method, params) }
    Chatty::Embedding.start
    # Ctrl-C (INT) and launchd's TERM. A trap handler may not take a Mutex, which closing the connections does, so the
    # stop runs on a thread of its own
    %w[INT TERM].each { |sig| trap(sig) { Thread.new { stop(s) } } }
    urls = Chatty.bind_ips.map { |ip| "http://#{Chatty.url_host(ip)}:#{Chatty.port}#{base_url}" }
    $stderr.puts "lcty-rb: #{urls.join(' ')}  (data: #{Chatty::DATA_DIR})"
    # A page opened from another origin cannot use /v1/rpc (LCTYSP-0012): say which ones can
    $stderr.puts "lcty-rb: pages may be opened from #{Rpc.allowed_origins.join(' ')}  (--allowed-origin)"
    settings = File.exist?(Chatty::SETTINGS_PATH) ? Chatty::SETTINGS_PATH : "none (#{Chatty::SETTINGS_PATH} does not exist)"
    $stderr.puts "lcty-rb: settings: #{settings}"
    users = auth ? "#{Chatty.basic_users.keys.join(', ')} (realm #{auth.realm.inspect})" : 'none (no --basic-auth)'
    $stderr.puts "lcty-rb: basic authentication: #{users}"
    begin
      s.start
    ensure
      Chatty::Embedding.stop # the child llama-server goes with the server
    end
  end
end

module Lcty
  # The command line: its options (those of server_settings.txt, LCTYSP-0010) override the file and the environment,
  # and start the server. lcty.rb takes no other argument: the tools are the scripts of tools/ (converting the
  # conversation files, hashing a password)
  def self.main(argv)
    args = begin
      Chatty.configure(argv.dup)
    rescue Chatty::SettingsError => e
      abort "lcty-rb: #{e.message}\n#{Chatty.option_parser({}).help}"
    end
    abort "lcty-rb: not an option: #{args.join(' ')} (the tools are in tools/)\n#{Chatty.option_parser({}).help}" unless
      args.empty?

    run
  end
end

Lcty.main(ARGV) if $PROGRAM_NAME == __FILE__
