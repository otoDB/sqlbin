# SPDX-FileCopyrightText: Yoran Heling <projects@yorhel.nl>
# SPDX-License-Identifier: AGPL-3.0-only
require "option_parser"
require "ini"
require "db"
require "pg"
require "sqlite3"
require "http/server"


CSS_BODY = {{ `gzip -nc style.css`.stringify }}
CSS_PATH = {{ "/" + `sha1sum style.css | head -c 16`.stringify + ".css" }}


config_path = "config.ini"

OptionParser.parse do |parser|
  parser.banner = "Usage: sqliaas [arguments]"
  parser.on("-c PATH", "--config=PATH", "Path to the configation file") {|p| config_path = p}
  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit
  end
end

class Conf
  getter db : String, storage : String, bind
  getter id_anon, name_anon
  getter id_header : (String|Nil), name_header : (String|Nil)

  def initialize(path)
    conf = INI.parse File.open path
    server = conf["server"]? || raise "Missing [server] configuration block"
    @db = server["db"]? || raise "Missing 'db' setting"
    @storage = server["storage"]? || raise "Missing 'storage' setting"
    @bind = server["bind"]? || "tcp://127.0.0.0:8000/"

    user = conf["user"]? || {} of String => String
    @id_anon = user["id_anon"]? || "anonymous"
    @name_anon = user["name_anon"]? || "Anonymous"
    @id_header = user["id_header"]?
    @name_header = user["name_header"]?
  end
end

begin
  config = Conf.new config_path
rescue ex
  puts "Error reading configuration from '#{config_path}': #{ex.message}"
  exit 1
end

db = DB.open config.db

class Storage
  @db : DB::Database

  def initialize(@path : String)
    Dir.mkdir_p @path, 0o700
    Dir.mkdir "#{@path}/db" if !Dir.exists? "#{@path}/db"
    Dir.mkdir "#{@path}/cache" if !Dir.exists? "#{@path}/cache"
    @db = DB.open "sqlite3://#{@path}/db/db.sqlite3"
    init_schema
  end

  private def init_schema
    ver = @db.scalar("PRAGMA user_version").as(Int64)
    if ver == 0
      @db.exec <<-SQL
      CREATE TABLE users (
        id     text PRIMARY KEY,
        name   text
      ) STRICT
      SQL
      @db.exec <<-SQL
      CREATE TABLE queries (
        id         int PRIMARY KEY,
        visibility int NOT NULL,
        created    int NOT NULL DEFAULT (unixepoch('now')),
        updated    int NOT NULL DEFAULT (unixepoch('now')),
        user       text NOT NULL REFERENCES users(id),
        title      text NOT NULL,
        sql        text NOT NULL,
        params     text NOT NULL,
        UNIQUE (user, title)
      ) STRICT
      SQL
      ver += 1
    end
    @db.exec "PRAGMA user_version = #{ver}"
  end

  def update_user(id, name)
    @db.exec "UPDATE users SET name = ?2 WHERE id = ?1 AND name <> ?2", id, name
  end

  def save_query(query, user_id, user_name)
    @db.exec "INSERT INTO users (id, name) VALUES (?, ?) ON CONFLICT (id) DO NOTHING", user_id, user_name
    id = Random::Secure.rand(Int64)
    @db.scalar(%{\
      INSERT INTO queries (id, visibility, user, title, sql, params) \
                   VALUES (?1, ?2,         ?3,   ?4,    ?5,  ?6) \
      ON CONFLICT (user, title) DO UPDATE SET \
        updated = unixepoch('now'), \
        visibility = ?2, \
        sql = ?5, \
        params = ?6 \
      RETURNING id\
    }, id, query.vis.value, user_id, query.title, query.input, query.stored_params.to_s).as(Int64)
  end

  def load_query(id)
    @db.query_one %{\
      SELECT q.title, q.sql, q.params, q.visibility, q.user, u.name \
        FROM queries q \
        JOIN users u ON u.id = q.user \
       WHERE q.id = ?}, id,
      as: {title: String, sql: String, params: String, visibility: Int32, user_id: String, user_name: String}
  end
end

storage = Storage.new config.storage


class Query
  getter input, analyze, title, vis

  # string when viewing, nil when editing
  getter id : (Nil | String)
  getter user_id : (Nil | String), user_name : (Nil | String)

  @analyze = uninitialized Bool
  @columns : (Nil | Array(String))
  @intcolumns = [] of Bool

  enum Visibility
    Private
    Unlisted
    Public
  end

  def initialize(params : URI::Params)
    @input = params["sql"]? || ""
    @title = params["title"]? || ""
    @vis = (params["vis"]? || "").to_i?.try {|v| v >= 0 && v <= 2 ? Visibility.new v : Visibility::Public} || Visibility::Public
    load_params params
  end

  def initialize(storage : Storage, @id : String)
    q = storage.load_query id.to_u64(16).to_i64!
    @title = q[:title]
    @input = q[:sql]
    @vis = Visibility.new q[:visibility]
    @user_id = q[:user_id]
    @user_name = q[:user_name]
    load_params URI::Params.parse(q[:params])
  end

  # For query params shared between read-only and editable queries
  private def load_params(params)
    @analyze = params.has_key? "analyze"
  end

  def sql
    @input.strip.gsub(/;$/, "") # Not very reliable, won't catch ';-- comment here'
  end

  # Grab the column names by running the query with a LIMIT 0.
  # Alternatives I've considered:
  # - EXPLAIN (VERBOSE): includes the column *expressions*, not their names/aliases.
  #   Does include cost and row estimates though, still might be useful.
  # - CREATE TEMPORARY VIEW: slower, prolly can't handle duplicate names, may have other limitations
  # - PREPARE + pg_prepared_statements: gives result *types* in version 16+, still no names
  # Why do I need the column names at all? See execute().
  def columns(db)
    @columns || begin
      q = db.query("SELECT * FROM (#{sql}\n) x LIMIT 0").as(PG::ResultSet)
      @columns = q.column_names
      @intcolumns = q.column_names.map_with_index {|_, i| q.column_type(i).in?(Int16,Int32,Int64)}
      q.close
      @columns.not_nil!
    end
  end

  def column_int?(db, i)
    columns db
    @intcolumns[i]
  end

  # Run the query and return a ResultSet.
  # The column names of the ResultSet should be ignored, use @columns instead.
  #
  # We have to cast the query columns to 'text' because crystal-pg uses the
  # binary protocol to fetch rows, which means formatting the results has
  # become our responsibility instead of Postgres', even though we can't
  # possibly be expected to do that for every possible type.
  # TODO: Find a way to use the text protocol instead? Or perhaps COPY? (easier to cache, perhaps?)
  def execute(db)
    q = String.build do |str|
      str << "SELECT"
      columns(db).each_with_index do |c, i|
        str << "," if i > 0
        str << " col_#{i}::text"
      end
      str << " FROM (#{sql}\n) x ("
      columns(db).each_index do |i|
        str << "," if i > 0
        str << " col_#{i}"
      end
      str << ")"
    end
    db.query q
  end

  def explain(db)
    String.build do |io|
      db.query_each("EXPLAIN #{@analyze ? "ANALYZE" : ""} #{sql}") do |r|
        io << r.read.to_s << "\n"
      end
    end
  end

  # Fields stored in the "params" column
  def stored_params
    p = URI::Params.new
    p["analyze"] = "1" if analyze
    p
  end

  # Fields passed around in our form (excluding "sql")
  def form_params
    p = stored_params
    p["vis"] = vis.value.to_s if vis != Visibility::Public
    p["title"] = title if title != ""
    p
  end

  def save(ctx)
    @title = "Unnamed" if @title == ""
    id = ctx.storage.save_query(self, ctx.user_id, ctx.user_name)
    sprintf "%016x", id.to_u64!
  end
end

# Embedding HTML as strings is garbage, but at least we get to create useful abstractions this way.
# Might want to look into using a HTML builder shard to clean this up, but I'm never enthusiastic about adding dependencies.
module HTML
  # Convenient wrapper to use HTML.escape in an io writer.
  # Might be more efficient to write this as an io->io filter instead.
  struct Escape
    def initialize(@s : String); end
    def to_s(io); HTML.escape @s, io; end
  end

  def self.esc(s); Escape.new(s); end

  def self.sql_error(io, ex)
    io << "<h1>SQL error</h1>"
    io << "<p>" << esc(ex.message.as(String)) << "</p>"
  end

  struct QueryTable
    def initialize(@ctx : Context, @query : Query); end
    def self.id; 't'; end
    def self.label; "Table"; end
    def to_s(io)
      return if @query.sql == ""
      begin
        columns = @query.columns @ctx.db
        t1 = Time.monotonic
        q = @query.execute @ctx.db
        t2 = Time.monotonic
      rescue ex
        return HTML.sql_error io, ex
      end
      io << "<table><thead><tr>"
      columns.each_with_index do |c, i|
        io << "<th" << (@query.column_int?(@ctx.db, i) ? %{ class="int"} : "") << ">"
        io << HTML.esc(c) << "</th>"
      end
      io << "</tr></thead>\
             <tbody>"
      num = 0
      # TODO: Max rows limit or something
      # TODO: Format URLs, insert <br>'s for multiline values, summarize large columns?
      q.each do
        num += 1
        io << "\n<tr>"
        q.column_count.times do |i|
          io << "<td" << (@query.column_int?(@ctx.db, i) ? %{ class="int"} : "") << ">"
          io << HTML.esc(q.read.to_s) << "</td>"
        end
        io << "</tr>"
      end
      q.close
      io << "\n</tbody></table>"
      io << "<p>" << num << " results in " << (t2-t1).total_seconds << " seconds.</p>"
    end
  end

  struct QueryExplain
    def initialize(@ctx : Context, @query : Query); end
    def self.id; 'e'; end
    def self.label; "Explain"; end
    def self.params; ["analyze"]; end
    def to_s(io)
      return if @query.sql == ""
      begin
        res = @query.explain @ctx.db
      rescue ex
        HTML.sql_error io, ex
      end
      io << %{\
        <fieldset>\
          <label><input type="checkbox" name="analyze" value="1"} << (@query.analyze ? " checked" : "") << %{>Analyze</label>\
          <br>\
          <button type="submit" name="tab" value="e">Update</button>\
        </fieldset>} if !@query.id
      io << "<pre>" << res << "</pre>"
    end
  end

  struct QueryGraph
    def initialize(@ctx : Context, @query : Query); end
    def self.id; 'g'; end
    def self.label; "Graph"; end
    def to_s(io)
      io << "<em>TODO</em>"
    end
  end

  struct QueryExport
    def initialize(@ctx : Context, @query : Query); end
    def self.id; 'x'; end
    def self.label; "Export"; end
    def to_s(io)
      io << "<em>TODO</em>"
    end
  end

  struct QuerySave
    def initialize(@ctx : Context, @query : Query); end
    def self.id; 's'; end
    def self.label; "Save"; end
    def self.params; ["title","vis"]; end
    def self.pre_header(io)
      # Need to ensure that the first submit button in the form is our save button,
      # otherwise hitting the enter key in an input won't save.
      io << %{<button class="hidden" type="submit" formaction="/" formmethod="post" name="save" value="1"></button>}
    end
    def to_s(io)
      # TODO: <select> to indicate which query to overwrite instead.
      io << %{\
        <fieldset>
          Title: <input type="text" name="title" value="} << HTML.esc(@query.title) << %{">\
          <br>
          If you already have a saved query with the this title, it will be overwritten.\
          <br>\
          Visibility: <select name="vis">\
            <option value="0"} << (@query.vis == Query::Visibility::Private  ? " selected" : "") << %{>Private</option>\
            <option value="1"} << (@query.vis == Query::Visibility::Unlisted ? " selected" : "") << %{>Unlisted</option>\
            <option value="2"} << (@query.vis == Query::Visibility::Public   ? " selected" : "") << %{>Public</option>\
          </select>\
          <br>\
          <button type="submit" formaction="/" formmethod="post" name="save" value="1">Save</button>\
        </fieldset>}
    end
  end

  class Render
    def initialize(@ctx : Context, @query : Query); end

    def header(io)
      # This will be more dynamic in the future. The second part at least.
      io << %{\
      <header>\
        <h1>SQLiaaS</h1>\
        <menu>\
          <li><a href="/">New</a></li>\
          <li><a href="">Schema</a></li>\
          <li><a href="">Explore</a></li>\
          <li><a href="">About</a></li>\
        </menu>\
        <menu>\
          <li>} << @ctx.user_name << %{</li>\
          <li><a href="/~} << @ctx.user_id << %{">My queries</a></li>\
        </menu>\
      </header>}
    end

    def main(io)
      tabs = [QueryTable, QueryExplain, QueryGraph, QueryExport, QuerySave]
      tab = tabs.find(tabs[0]) {|t| t.id == @ctx.query_params["tab"]?.try(&.[0]?) }
      params = @query.form_params
      qid = @query.id
      if qid
        io << %{\
          <h2>} << HTML.esc(@query.title) << %{</h2> \
          by <a href="/~} << HTML.esc(@query.user_id||"") << %{">} << HTML.esc(@query.user_name||"") << %{</a>}
        if @query.input.count('\n') > 4
          io << %{
            <details>\
              <summary>\
                <pre>} << HTML.esc(@query.input.split("\n")[0..2].join("\n")) << %{</pre>\
                <pre class="ellipsis">[...]</pre>
              </summary>\
              <pre>} << HTML.esc(@query.input.split("\n")[3..].join("\n")) << %{</pre>\
            </details>}
        else
          io << "<pre>" << HTML.esc(@query.input) << "</pre>"
        end
        io << "<nav>"
        tabs.each do |t|
          next if t == QuerySave
          next if t == QueryGraph # TODO: Display when a graph has been configured
          io << %{<a href="/} << qid << (t == QueryTable ? "" : "/"+t.id) << %{"\
            class="tab} << (t == tab ? " sel" : "") << %{">} << t.label << %{</a>}
        end
        io << %{<form action="/">\
          <input type="hidden" name="sql" value="} << HTML.esc(@query.input) << %{">\
          <input type="hidden" name="tab" value="} << tab.id << %{">}
        params.each do |k,v|
          io << %{<input type="hidden" name="} << k << %{" value="} << HTML.esc(v) << %{">}
        end
        io << %{<button type="submit">} << (@ctx.user_id == @query.user_id ? "Edit" : "Copy and edit") << "</button>"
        io << "</nav>"
      else
        io << %{\
        <form>\
          <textarea placeholder="SQL goes here..." name="sql" \
              rows=} << (@query.input.count('\n')+1).clamp(10,20) <<
              ">" << HTML.esc(@query.input) << %{</textarea>\
          <nav>}
        tab.pre_header io if tab.responds_to? :pre_header
        tabs.each do |t|
          io << %{<button type="submit" class="tab} << (t == tab ? " sel" : "") << %{" name="tab" value="} << t.id << %{">}
          io << t.label << %{</button>}
          t.params.each do |p|
            io << %{<input type="hidden" name="#{p}" value="#{params[p]}">} if params[p]?
          end if t != tab && t.responds_to? :params
        end
        if tab.in?(QueryTable, QueryExplain, QueryGraph)
          io << %{<button type="submit" name="tab" value="} << tab.id << %{">Run</button>}
        end
      end
      io << "</nav>"
      io << tab.new @ctx, @query
      io << "</form>" if qid == nil
      io << "</main>"
    end

    def to_s(io)
      io.content_type = "text/html; charset=utf8"
      io.headers["Content-Security-Policy"] = "default-src 'none'; img-src 'self'; style-src 'self'; form-action 'self'; frame-ancestors 'none'"
      io << %{\
        <!DOCTYPE html>\
        <html>\
        <head>\
          <link href="} << CSS_PATH << %{" rel="stylesheet">\
          <title>} << (@query.id ? @query.title : "New query") << %{</title>\
        </head>\
        <body>}
      header io
      io << "<main>"
      main io
      io << "<main></body></html>"
    end
  end
end


class Context
  getter config, db, storage, req
  getter user_id : String, user_name : String

  def initialize(@config : Conf, @db : DB::Database, @storage : Storage, @req : HTTP::Request)
    @user_id   = config.id_header  .try {|h| @req.headers[h]? || config.id_anon  } || config.id_anon
    @user_name = config.name_header.try {|h| @req.headers[h]? || config.name_anon} || config.name_anon
    storage.update_user user_id, user_name
  end

  def query_params
    @req.query_params
  end
end

def not_found(res)
  res.status = HTTP::Status::NOT_FOUND
  res.content_type = "text/plain"
  res << "404 Page Not Found"
end

server = HTTP::Server.new do |context|
  req, res = context.request, context.response
  ctx = Context.new config, db, storage, req
  puts "[#{Time.local}] #{req.remote_address} #{req.method} #{req.path}"
  if req.path == "/robots.txt"
    res.content_type = "text/plain"
    res << "User-agent: *\nDisallow: /\n"
  elsif req.path == CSS_PATH
    res.content_type = "text/css"
    res.headers["Cache-Control"] = "max-age=31536000"
    res.headers["Content-Encoding"] = "gzip"
    res.print CSS_BODY
  elsif req.path == "/" && req.method == "POST"
    query = Query.new req.form_params
    id = query.save ctx
    res.status = HTTP::Status::SEE_OTHER
    res.headers["Location"] = "/#{id}"
  elsif req.path == "/"
    query = Query.new ctx.query_params
    res << HTML::Render.new ctx, query
  elsif req.path =~ /^\/([0-9a-f]{16})(?:\/([tegx]))?$/
    begin
      query = Query.new storage, $1
    rescue ex
      next not_found res
    end
    if query.vis == Query::Visibility::Private && query.user_id != ctx.user_id
      res.status = HTTP::Status::FORBIDDEN
      res.content_type = "text/plain"
      res << "This query is marked as private"
    else
      req.query_params["tab"] = $2 if $2?
      res << HTML::Render.new ctx, query
    end
  else
    not_found res
  end
end

server.bind config.bind
server.each_address {|a| puts "Listening on #{a}"}
server.listen
db.close
