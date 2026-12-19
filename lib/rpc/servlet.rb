# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# -*- encoding: utf-8 -*-
# /v1/rpc: JSON-RPC 2.0 (prototype) over a WebSocket (GET with Upgrade), which carries requests, their responses and
# the notifications of every change. There is no other transport: a page always has a WebSocket. Mounted at /v1/rpc by
# lcty.rb.
#
# Every change gets the next number of the global version, "<boot id>.<seq>": the boot id is new at every start, so a
# client that sees another one knows the server restarted and its history of notifications is gone.
#
# Both ends speak the same protocol. In initialize each end declares the methods it receives (capabilities.receives),
# and a notification goes only to the connections that declared it. The methods are described in
# docs/specs/LCTYSP-0012_rpc-protocol.openrpc.yml, read at startup and returned by rpc.discover.

require 'json'
require 'securerandom'
require 'set'
require 'uri'
require 'webrick'
require 'yaml'
require_relative 'websocket'
require_relative 'conv_store'
require_relative '../embedding'
require_relative '../tag_store'

module Lcty
  module Rpc
    PARSE_ERROR = -32_700
    INVALID_REQUEST = -32_600
    METHOD_NOT_FOUND = -32_601
    INVALID_PARAMS = -32_602
    INTERNAL_ERROR = -32_603

    # The OpenRPC document of the protocol (the YAML is the source; rpc.discover answers it as JSON)
    DOC_PATH = File.expand_path('../../docs/specs/LCTYSP-0012_rpc-protocol.openrpc.yml', __dir__)
    DOC = YAML.safe_load(File.read(DOC_PATH)).freeze

    # One open WebSocket: the methods its page receives (empty until initialize), the actorId initialize assigned it,
    # and its own queue of messages to send. A thread of its own sends them in order, so a page that stops reading holds
    # up nobody else: when its queue grows past Peer.queue_max, the connection is closed and the page reconnects.
    class Peer
      class << self
        attr_accessor :queue_max # messages waiting to be sent before the connection is dropped
      end
      self.queue_max = 1024

      attr_reader :conn
      attr_accessor :receives, :actor_id, :subscription

      def initialize(conn)
        @conn = conn
        @receives = Set.new
        @actor_id = nil
        @subscription = nil # the one conversation (cid) whose elements this page follows
        @queue = Queue.new
        @sender = Thread.new { send_loop }
        @ask_lock = Mutex.new
        @asked = 0
        @waiting = {}
      end

      # Queue a message to send; never waits. Responses and notifications go through the same queue, so they keep the
      # order in which they were produced.
      def push(text)
        return if @queue.closed?
        if @queue.size >= Peer.queue_max
          abort # too far behind: dropping the connection makes the page reconnect and read again
          return
        end
        @queue << text
      end

      # Stop sending when the session ends: what is queued is still sent, then the sender thread ends
      def finish
        @queue.close
        @sender.join(5)
      end

      # Drop the connection at once (never waits: the sender may be stuck in a write)
      def abort
        @queue.close
        @conn.abort
      end

      # Send the page a request; the block gets the result (or nil for an error) when the response comes. Responses
      # that never come are the caller's to give up on.
      def ask(method, params, &on_result)
        id = nil
        @ask_lock.synchronize do
          @asked += 1
          id = "s#{@asked}" # the server's ids are strings, so they never look like the page's
          @waiting[id] = on_result
        end
        push(JSON.generate('jsonrpc' => '2.0', 'method' => method, 'params' => params, 'id' => id))
      end

      # A response the page sent to one of the server's requests
      def deliver(msg)
        cb = @ask_lock.synchronize { @waiting.delete(msg['id']) }
        cb&.call(msg.key?('error') ? nil : msg['result'])
      end

      private

      def send_loop
        while (text = @queue.pop)
          @conn.send_text(text)
        end
      rescue IOError, SystemCallError
        @queue.close
      end
    end

    # The open connections and the global version. The lock is a write lock: a change runs inside commit, which writes
    # it, numbers it and queues its notification for every connection that receives it before the next change starts,
    # so notifications are queued in version order. Sending happens outside the lock, on each connection's own thread.
    class Hub
      def initialize
        @boot = SecureRandom.hex(4)
        @seq = 0
        @conns = Set.new
        @lock = Mutex.new
        @closing = false # close_all has run: no connection is taken any more
      end

      def version
        @lock.synchronize { "#{@boot}.#{@seq}" }
      end

      # Read under the lock, so that what is read and the version returned belong together: [what the block returns,
      # version]
      def read
        @lock.synchronize { [yield, "#{@boot}.#{@seq}"] }
      end

      # The open connections that receive method
      def receivers(method)
        @lock.synchronize { @conns.select { |c| c.receives.include?(method) } }
      end

      # Take an open connection; false when the server is stopping (close_all has run), and the connection is to be
      # closed at once: its handshake was answered as the server stopped, after close_all took the list it closes
      def add(conn)
        @lock.synchronize do
          next false if @closing
          @conns << conn
          true
        end
      end

      # Take connections again after close_all (the tests, which stop the hub more than once in one process)
      def reopen
        @lock.synchronize { @closing = false }
      end

      def remove(conn)
        @lock.synchronize { @conns.delete(conn) }
      end

      # The server is stopping (LCTYSP-0012): every connection gets a close frame with 1001 (going away), and one still
      # open after grace seconds is dropped. WEBrick waits for the thread of every request before it stops, and a
      # connection's thread reads until the page closes it, so without this a page left open kept the server running.
      # Each close frame is sent on a thread of its own: a sender stuck writing to a page that stopped reading holds
      # the write lock, and dropping needs no lock. From then on no connection is taken (add): one whose handshake was
      # answered as the server stopped would otherwise be missed here and keep the server running.
      def close_all(grace = Rpc.close_grace)
        peers = @lock.synchronize do
          @closing = true
          @conns.to_a
        end
        peers.each { |p| Thread.new { p.conn.close(1001) } }
        deadline = Time.now + grace
        sleep 0.05 while Time.now < deadline && peers.any? { |p| @lock.synchronize { @conns.include?(p) } }
        peers.each(&:abort)
        peers.size
      end

      # Send a notification that is not a change of c/ or t/ (vectors.<name>.changed) to every connection that
      # receives method, under the lock so that it keeps its order with the changes
      def broadcast(method, params)
        @lock.synchronize do
          text = nil
          @conns.each { |c| c.push(text ||= JSON.generate('jsonrpc' => '2.0', 'method' => method, 'params' => params)) if c.receives.include?(method) }
        end
      end

      # Follow the elements of one conversation (nil: none), replacing what the connection followed. Done under the
      # lock, so the last id and the version returned are those right before the first notification it will get.
      def subscribe(peer, cid)
        @lock.synchronize do
          last = cid && ConvStore.last_id(cid)
          peer.subscription = cid
          [last, "#{@boot}.#{@seq}"]
        end
      end

      # Run the change and announce it as one method notification, c.batch.updated for c/ and t.batch.updated for t/
      # (LCTYSP-0014). The block returns the records of the change, [{store, op, row}, ...], in the order they are
      # applied; they share its version and name the actor that made it (null for a change the server makes itself
      # through Chatty.commit, peer nil). Records of the stores in SUBSCRIBED go only to the connections following their conversation; a connection
      # left with no record gets nothing.
      def commit(peer, method = BATCH)
        @lock.synchronize do
          records = yield
          @seq += 1
          version = "#{@boot}.#{@seq}"
          msgs = {}
          @conns.each do |c|
            next unless c.receives.include?(method)
            mine = records.reject { |r| SUBSCRIBED.include?(r['store']) && c.subscription != r['row']['cid'] }
            next if mine.empty?
            c.push(msgs[mine] ||= JSON.generate('jsonrpc' => '2.0', 'method' => method, 'params' => {
                                                       'version' => version, 'actorId' => peer&.actor_id, 'records' => mine
                                                     }))
          end
          version
        end
      end
    end

    # The one notification of every change of c/
    BATCH = 'c.batch.updated'
    # The stores whose records go only to the connections following their conversation (c.subscribe)
    SUBSCRIBED = %w[c_html c_stats].freeze

    HUB = Hub.new
    class << self
      attr_accessor :holds_timeout # seconds to wait for the pages' answers to c.cmd.holds
      attr_accessor :close_grace # seconds a page has to close its connection when the server stops
    end
    self.holds_timeout = 2.0
    self.close_grace = 1.0

    # The methods the server receives: name => ->(params, peer) { result }, peer the connection of the request.
    METHODS = {
      'initialize' => lambda do |p, peer|
        receives = p.dig('capabilities', 'receives') || []
        unless receives.is_a?(Array) && receives.all? { |m| m.is_a?(String) }
          raise Error.new(INVALID_PARAMS, 'capabilities.receives must be an array of method names')
        end
        peer.receives = Set.new(receives)
        peer.actor_id ||= SecureRandom.uuid # one per connection, kept if initialize is sent again
        { 'protocol' => 'lcty-rpc-prototype', 'version' => HUB.version, 'actorId' => peer.actor_id,
          'capabilities' => { 'receives' => METHODS.keys + Rpc.vector_methods.keys } }
      end,

      'rpc.discover' => ->(_p, _peer) { DOC },

      'c.create' => lambda do |p, peer|
        cid = p['cid']
        version = HUB.commit(peer) do
          ConvStore.create(cid, created_at: p['createdAt'], title: p['title'], lang: p['lang'],
                                title_max_size: p['titleMaxSize'], lcty_version: p['lctyVersion'])
          [Rpc.meta_record(cid), Rpc.count_record(cid, 0)]
        end
        { 'version' => version }
      end,

      # Append one element, one method per element: {cid, after, attrs, innerHTML} (no innerHTML for the lcty-cmd)
      'c.append.msg' => ->(p, peer) { Rpc.append(p, peer, 'lcty-msg', p['innerHTML']) },
      'c.append.thinking' => ->(p, peer) { Rpc.append(p, peer, 'lcty-thinking', p['innerHTML']) },
      'c.append.cmd' => ->(p, peer) { Rpc.append(p, peer, 'lcty-cmd', '') },

      # Remove the last element: {cid, id}. What was measured of a reply goes with it (lcty_c.sqlite)
      'c.unappend' => lambda do |p, peer|
        version = HUB.commit(peer) do
          count = ConvStore.remove(p['cid'], p['id'])
          Rpc.c_store&.delete_message_stats(p['id']) if p['id'].to_s.start_with?('msg-m-')
          [{ 'store' => 'c_html', 'op' => 'unappend', 'row' => { 'cid' => p['cid'], 'id' => p['id'] } },
           Rpc.meta_record(p['cid']), Rpc.count_record(p['cid'], count)]
        end
        # Its rows of the vector pair are filled with NaN (LCTYSP-0019), after the line is gone from the file
        Chatty::Embedding.messages_removed([Regexp.last_match(1)]) if /\Amsg-[um]-(.+)\z/ =~ p['id'].to_s
        { 'version' => version }
      end,

      # Follow one conversation: {cid, last}. last is the id of the last element the page holds; the result says
      # whether it is still the last one (stale: the page reads the conversation again).
      'c.subscribe' => lambda do |p, peer|
        cid = p['cid']
        ConvStore.path(cid) if cid # checks the id
        last, version = HUB.subscribe(peer, cid)
        { 'version' => version, 'last' => last, 'current' => cid.nil? || last == p['last'] }
      end,

      # Whether some page holds the lcty-cmd: {cid, id}. The server keeps no record of it: it asks every other connected
      # page that receives c.cmd.holds and waits for their answers (at most Rpc.holds_timeout). A page that does not answer
      # in time counts as not holding it.
      'c.cmd.held' => lambda do |p, peer|
        ConvStore.path(p['cid'])
        askees = HUB.receivers('c.cmd.holds') - [peer]
        lock = Mutex.new
        arrived = ConditionVariable.new
        answers = []
        askees.each do |c|
          c.ask('c.cmd.holds', 'cid' => p['cid'], 'id' => p['id']) do |r|
            lock.synchronize do
              answers << [c, r]
              arrived.signal
            end
          end
        end
        deadline = Time.now + Rpc.holds_timeout
        lock.synchronize do
          loop do
            holder = answers.find { |_c, r| r.is_a?(Hash) && r['holds'] == true }
            return { 'held' => true, 'actorId' => holder[0].actor_id } if holder
            left = deadline - Time.now
            break if answers.size == askees.size || left <= 0
            arrived.wait(lock, left) # Ruby 2.6 has no Queue#pop(timeout:)
          end
        end
        { 'held' => false, 'actorId' => nil }
      end,

      # The meta of every conversation: what a page reads to fill its list, or again after reconnecting
      'c.list' => lambda do |_p, _peer|
        items, version = HUB.read { ConvStore.list_meta }
        { 'version' => version, 'items' => items }
      end,

      # Every cached count of elements, the rows of c_recordcount: what a page reads to fill it, or again after
      # reconnecting. Read under the lock, as c.list, since a change writes its count before its version is given.
      'c.recordcount.list' => lambda do |_p, _peer|
        items, version = HUB.read { ConvStore.list_record_counts }
        { 'version' => version, 'items' => items }
      end,

      # Every row of t_has_many_c, which conversations each tag has, with the version they belong to (LCTYSP-0014):
      # read whenever a page is shown and after reconnecting. Read under the lock, as c.list, since a change of the tags
      # (c.update.tags) is written under it.
      't.c.list' => lambda do |_p, _peer|
        items, version = HUB.read { Rpc.tags&.list || [] }
        { 'version' => version, 'items' => items }
      end,

      # Record what was measured of a reply: {cid, id, timings, usage, client}. Announced with a c_stats record to the
      # pages following the conversation, which show it (they read the others with c.stats.list); no copy in a
      # database of the browser holds it
      'c.stats.put' => lambda do |p, peer|
        version = HUB.commit(peer) do
          ConvStore.put_stats(p)
          row = { 'cid' => p['cid'], 'id' => p['id'] }.merge(Chatty::CStore::STATS.map { |k| [k, p[k]] }.to_h)
          [{ 'store' => 'c_stats', 'op' => 'put', 'row' => row }]
        end
        { 'version' => version }
      end,

      # What was measured of every reply of a conversation: {cid}
      'c.stats.list' => ->(p, _peer) { { 'items' => ConvStore.list_stats(p['cid']) } },

      # Change the title: {cid, title}. The server fits it into the slot; the result is the title as written.
      'c.update.title' => lambda do |p, peer|
        title = nil
        version = HUB.commit(peer) do
          title = ConvStore.update_title(p['cid'], p['title'])
          [Rpc.meta_record(p['cid'])]
        end
        { 'version' => version, 'title' => title }
      end,

      # Replace the tags of a conversation of either format: {cid, tags}. Announced as t.batch.updated with the actor
      # that made it (LCTYSP-0014). Allowed while an lcty-cmd holds the conversation: the tags are not in the file.
      'c.update.tags' => lambda do |p, peer|
        version = HUB.commit(peer, Chatty::TagStore::BATCH) { ConvStore.update_tags(p['cid'], p['tags']) }
        { 'version' => version }
      end,

      # Delete a conversation of either format: {cid}. Announced as c.batch.updated (it leaves c_meta and
      # c_recordcount), then, apart, as t.batch.updated for its tags. A conversation already gone is no error.
      'c.delete' => lambda do |p, peer|
        cid = p['cid']
        gone = nil
        version = HUB.commit(peer) do
          gone = ConvStore.delete(cid)
          next [] unless gone
          %w[c_meta c_recordcount].map { |s| { 'store' => s, 'op' => 'delete', 'row' => { 'cid' => cid } } }
        end
        # Its rows of the vector pair are filled with NaN (LCTYSP-0019)
        Chatty::Embedding.messages_removed(gone) if gone
        version = HUB.commit(peer, Chatty::TagStore::BATCH) { Rpc.tags&.replace_conversation_tags(cid, []) || [] }
        { 'version' => version }
      end,

      # Every tag definition, the rows of t_full, with the ETag of the set and the version they belong to (LCTYSP-0014):
      # read whenever a page is shown and after reconnecting. Read under the lock, as c.list, since a change of them is
      # written under it.
      't.list' => lambda do |_p, _peer|
        (body, etag), version = HUB.read { Rpc.tag_files.all }
        { 'version' => version, 'etag' => etag, 'items' => body['tags'] }
      end,

      # Replace every tag definition: {tags, etag}, etag the one of the set the page edited (CHANGED when the set is no
      # longer that one). Announced as t.batch.updated with the t_full rows that went and came and the new t_set.
      't.replace' => lambda do |p, peer|
        raise Error.new(INVALID, 'etag must be a string') unless p['etag'].is_a?(String) && !p['etag'].empty?
        etag = nil
        version = HUB.commit(peer, Chatty::TagStore::BATCH) do
          Rpc.tag_change { etag = Rpc.tag_files.replace_all({ 'tags' => p['tags'] }, p['etag']) }
        end
        { 'version' => version, 'etag' => etag }
      end,

      # Add a memory item to the tag in file: {file, text, source}. Announced as t.batch.updated with the tag's t_full
      # row and the new t_set. The result has the item as written, {id, text, at, source?}.
      't.memory.add' => lambda do |p, peer|
        item = nil
        version = HUB.commit(peer, Chatty::TagStore::BATCH) do
          Rpc.tag_change { item = Rpc.tag_files.add_memory(p['file'], p['text'], p['source']) }
        end
        { 'version' => version, 'item' => item }
      end
    }.freeze

    # Run a change of the tag definitions and return its records: a t_full delete ({file}) for each file that went, a
    # put (the tag) for each that came or changed, then the t_set put ({etag}). The errors of TagFiles become RPC
    # errors: a stale or missing etag CHANGED, no such file NO_TAG, the others INVALID.
    def self.tag_change
      before, = tag_files.all
      yield
      after, etag = tag_files.all
      old = before['tags'].to_h { |t| [t['file'], t] }
      new = after['tags'].to_h { |t| [t['file'], t] }
      (old.keys - new.keys).map { |f| { 'store' => 't_full', 'op' => 'delete', 'row' => { 'file' => f } } } +
        new.reject { |f, t| old[f] == t }.values.map { |t| { 'store' => 't_full', 'op' => 'put', 'row' => t } } +
        [{ 'store' => 't_set', 'op' => 'put', 'row' => { 'etag' => etag } }]
    rescue Chatty::HttpError => e
      code = { 412 => CHANGED, 428 => CHANGED, 404 => NO_TAG }.fetch(e.status, INVALID)
      raise Error.new(code, e.message)
    end

    UNAVAILABLE = 7 # semantic search cannot be used now: no embedding server, or it is not ready

    # Embed a query for the vector pair: {text} => {vector}, the 256 Float32 LE of the query (L2-normalized) in base64
    # (LCTYSP-0019)
    EMBED = lambda do |p, _peer|
      text = p['text']
      raise Error.new(INVALID_PARAMS, 'text must be a string') unless text.is_a?(String)
      max = Chatty::Embedding::Indexer::PART_CHARS
      raise Error.new(INVALID, "text must be at most #{max} characters") if text.size > max
      { 'vector' => Base64.strict_encode64(Chatty::Embedding.embed_query(text).pack('e*')) }
    rescue Chatty::Embedding::Unavailable => e
      raise Error.new(UNAVAILABLE, "semantic search is unavailable: #{e.message}")
    end

    module_function

    # The methods named after the vector pair (that of the model of the settings until lib/embedding.rb is started,
    # when they answer UNAVAILABLE): vectors.<name>.embed
    def vector_methods
      name = Chatty::Embedding.name || Chatty::Embedding.pair_name
      { "vectors.#{name}.embed" => EMBED, "vectors.#{Chatty::Embedding::ACTIVE_PAIR}.embed" => EMBED }
    end

    # Append one element of tag after the element named, and announce it with a c_html record of the element as written:
    # its tag and attributes, not its presentation. No HTML goes to a browser over /v1/rpc: a page makes the
    # presentation itself, from the text in the attributes (LCTYSP-0012). A user or model message is queued for
    # embedding (LCTYSP-0019).
    def append(p, peer, tag, inner)
      attrs = nil
      version = HUB.commit(peer) do
        attrs, count = ConvStore.append(p['cid'], p['after'], tag, p['attrs'], inner)
        [{ 'store' => 'c_html', 'op' => 'append',
           'row' => { 'cid' => p['cid'], 'after' => p['after'], 'tag' => tag, 'attrs' => attrs } },
         meta_record(p['cid']), count_record(p['cid'], count)]
      end
      if tag == 'lcty-msg' && %w[user model].include?(attrs['data-role'])
        Chatty::Embedding.message_added(p['cid'], attrs['id'].sub(/\Amsg-[um]-/, ''))
      end
      { 'version' => version, 'attrs' => attrs }
    end

    # The record of a conversation's meta, the row of c_meta
    def meta_record(cid)
      { 'store' => 'c_meta', 'op' => 'put', 'row' => ConvStore.meta(cid) }
    end

    # The record of a conversation's number of elements, the row of c_recordcount
    def count_record(cid, count)
      { 'store' => 'c_recordcount', 'op' => 'put', 'row' => { 'cid' => cid, 'count' => count } }
    end

    # The response to one decoded request (a Hash), or nil for a notification
    def call(req, peer)
      unless req.is_a?(Hash) && req['jsonrpc'] == '2.0' && req['method'].is_a?(String) &&
             (!req.key?('params') || req['params'].is_a?(Hash))
        return error_response(req.is_a?(Hash) ? req['id'] : nil, INVALID_REQUEST, 'invalid request')
      end
      notification = !req.key?('id')
      fn = METHODS[req['method']] || vector_methods[req['method']]
      result =
        begin
          raise Error.new(METHOD_NOT_FOUND, "method not found: #{req['method']}") unless fn
          fn.call(req['params'] || {}, peer)
        rescue Error => e
          return notification ? nil : error_response(req['id'], e.code, e.message, e.data)
        rescue StandardError => e
          warn "rpc #{req['method']}: #{e.class}: #{e.message}"
          return notification ? nil : error_response(req['id'], INTERNAL_ERROR, 'internal error')
        end
      notification ? nil : { 'jsonrpc' => '2.0', 'result' => result, 'id' => req['id'] }
    end

    # Whether a message from a page is a response (to a request of the server) rather than a request
    def response?(text)
      msg = JSON.parse(text) rescue nil
      msg.is_a?(Hash) && !msg.key?('method') && msg.key?('id') && (msg.key?('result') || msg.key?('error'))
    end

    # The response text to a message (a request or a batch), or nil when nothing is to be answered
    def handle(text, peer)
      msg = begin
        JSON.parse(text)
      rescue JSON::ParserError
        return JSON.generate(error_response(nil, PARSE_ERROR, 'parse error'))
      end
      if msg.is_a?(Array)
        return JSON.generate(error_response(nil, INVALID_REQUEST, 'empty batch')) if msg.empty?
        out = msg.map { |r| call(r, peer) }.compact
        return out.empty? ? nil : JSON.generate(out)
      end
      (r = call(msg, peer)) && JSON.generate(r)
    end

    def error_response(id, code, message, data = nil)
      err = { 'code' => code, 'message' => message }
      err['data'] = data if data
      { 'jsonrpc' => '2.0', 'error' => err, 'id' => id }
    end

    # The origins whose pages may use /v1/rpc: --allowed-origin of server_settings.txt or the command line, or
    # LCTY_ALLOWED_ORIGIN (Chatty.allowed_origins, LCTYSP-0010), or else the server's own: every address it listens on
    # (Chatty.bind_ips) at its port, and localhost when one of them is 127.0.0.1. Compared with the Origin a browser sends, so a page of another site cannot get in even when its
    # name resolves to this server (DNS rebinding): comparing Origin with Host would let it, since the browser sends
    # the attacker's name in both.
    def self.default_origins
      set = Chatty.allowed_origins || []
      return set.map { |o| normalize_origin(o) }.compact unless set.empty?
      own = Chatty.bind_ips.map { |ip| "http://#{Chatty.url_host(ip)}:#{Chatty.port}" }
      own << "http://localhost:#{Chatty.port}" if Chatty.bind_ips.include?('127.0.0.1')
      own
    end

    # An origin as browsers send it: scheme://host[:port], lower case, the default port left out
    def self.normalize_origin(o)
      uri = URI.parse(o.to_s.strip) rescue nil
      return nil unless uri&.scheme && uri.host
      port = uri.port == uri.default_port ? '' : ":#{uri.port}"
      "#{uri.scheme.downcase}://#{uri.host.downcase}#{port}"
    end

    class << self
      attr_writer :allowed_origins

      def allowed_origins
        @allowed_origins ||= default_origins
      end
    end

    # An allowed Origin, or no Origin at all (a client that is not a browser cannot be made to send this on a page's
    # behalf)
    def origin_ok?(req)
      origin = req['origin']
      return true if origin.nil?
      Rpc.allowed_origins.include?(Rpc.normalize_origin(origin))
    end

    # The line logged when a page's Origin is refused: the Origin as sent (quoted, at most 200 characters, since the page
    # chose it) and the allowed origins, so that the line to add to server_settings.txt can be read from the log. The
    # page gets only "cross-origin".
    def refusal(origin)
      "lcty-rb: /v1/rpc refused the Origin #{origin.to_s[0, 200].inspect}; allowed: " \
        "#{Rpc.allowed_origins.join(' ')} (add --allowed-origin=<origin> to #{Chatty::SETTINGS_PATH})"
    end

    class Servlet < WEBrick::HTTPServlet::AbstractServlet
      # A body read before the answer 405, at most; a larger one is left unread
      BODY_READ = 65_536

      # Another method is not a transport: 405. The body is read first, when it is small: WEBrick closes the connection
      # after the answer, and a socket closed with data still unread is reset, which the client can get before it reads
      # the 405
      def method_not_allowed(req, res)
        req.body if req.content_length.to_i <= BODY_READ
        res['Allow'] = 'GET'
        raise WEBrick::HTTPStatus::MethodNotAllowed, "#{req.request_method} is not a transport of /v1/rpc"
      end
      %w[do_POST do_PUT do_DELETE do_PATCH].each { |m| alias_method m, :method_not_allowed }

      def do_GET(req, res)
        unless Rpc.origin_ok?(req)
          warn Rpc.refusal(req['origin'])
          res.status = 403
          res.body = 'cross-origin'
          return
        end
        unless WebSocket.upgrade?(req)
          res.status = 426
          res['Upgrade'] = 'websocket'
          res.body = 'open a WebSocket'
          return
        end
        conn = WebSocket.accept(req)
        # The request was HTTP/1.1, so WEBrick would wait for another request on the socket (up to RequestTimeout)
        # before closing it, and the client waits for that close: end the connection as soon as the WebSocket ends
        res.keep_alive = false
        peer = Peer.new(conn)
        begin
          # The server is stopping (Hub#close_all ran before this connection was taken): going away, at once
          return conn.close(1001) unless HUB.add(peer)

          while (msg = conn.read_message)
            type, data = msg
            next conn.close(1003) unless type == :text
            next peer.deliver(JSON.parse(data)) if Rpc.response?(data) # an answer to one of the server's requests
            out = Rpc.handle(data, peer)
            peer.push(out) if out # after the notifications this request queued
          end
        rescue WebSocket::ProtocolError
          conn.close(1002)
        rescue IOError, SystemCallError
          nil
        ensure
          HUB.remove(peer)
          peer.finish
          conn.close
        end
      end
    end
  end
end
