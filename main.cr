# SPDX-FileCopyrightText: Yoran Heling <projects@yorhel.nl>
# SPDX-License-Identifier: AGPL-3.0-only
require "ini"
require "db"
require "pg"
require "http/server"


CSS_BODY = {{ `gzip -nc style.css`.stringify }}
CSS_PATH = {{ "/" + `sha1sum style.css | head -c 16`.stringify + ".css" }}


module Conf
  # TODO: Error reporting could be a lot nicer
  # Also TODO: Config path from command line
  CONF = INI.parse File.open "config.ini"
  DB_URL = CONF[""]["db"]
  BIND = CONF[""]["bind"]? || "tcp://127.0.0.0:8000/"
end

db = DB.open Conf::DB_URL


class Query
  getter input, analyze : Bool

  @db : DB::Connection
  @columns : (Nil | Array(String))
  @intcolumns = [] of Bool

  def initialize(@db, params : URI::Params)
    @input = params["sql"]? || ""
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
  def columns
    @columns || begin
      q = @db.query "SELECT * FROM (#{self.sql}\n) x LIMIT 0"
      @columns = q.column_names
      @intcolumns = q.column_names.map_with_index {|_, i| q.column_type(i).in?(Int16,Int32,Int64)}
      q.close
      @columns.not_nil!
    end
  end

  def column_int?(i)
    columns
    @intcolumns[i]
  end

  # Run the query and return a ResultSet.
  # The column names of the ResultSet should be ignored, use @columns instead.
  #
  # We have to cast the query columns to 'text' because crystal-pg uses the
  # binary protocol to fetch rows, which means formatting the results has
  # become our responsibility instead of Postgres', even though we can't
  # possibly be expected to do that for every possible type.
  # TODO: Find a way to use the text protocol instead?
  def execute
    sql = String.build do |str|
      str << "SELECT"
      self.columns.each_with_index do |c, i|
        str << "," if i > 0
        str << " col_#{i}::text"
      end
      str << " FROM (#{self.sql}\n) x ("
      self.columns.each_index do |i|
        str << "," if i > 0
        str << " col_#{i}"
      end
      str << ")"
    end
    @db.query sql
  end

  def explain
    String.build do |io|
      @db.query_each("EXPLAIN #{@analyze ? "ANALYZE" : ""} #{self.sql}") do |r|
        io << r.read.to_s << "\n"
      end
    end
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
    # TODO: might want to verify that we actually got an SQL exception and not something else
    io << "<h1>SQL error</h1>"
    io << "<p>" << esc(ex.message.as(String)) << "</p>"
  end

  struct QueryTable
    def initialize(@req : HTTP::Request, @query : Query); end
    def self.id; 't'; end
    def self.label; "Table"; end
    def to_s(io)
      return if @query.sql == ""
      begin
        columns = @query.columns
        t1 = Time.monotonic
        q = @query.execute
        t2 = Time.monotonic
      rescue ex
        return HTML.sql_error io, ex
      end
      io << "<table><thead><tr>"
      columns.each_with_index do |c, i|
        io << "<th" << (@query.column_int?(i) ? %{ class="int"} : "") << ">"
        io << HTML.esc(c) << "</th>"
      end
      io << "</tr></thead>\
             <tbody>"
      num = 0
      # TODO: Max rows limit or something
      q.each do
        num += 1
        io << "\n<tr>"
        q.column_count.times do |i|
          io << "<td" << (@query.column_int?(i) ? %{ class="int"} : "") << ">"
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
    def initialize(@req : HTTP::Request, @query : Query); end
    def self.id; 'e'; end
    def self.label; "Explain"; end
    def self.params; ["analyze"]; end
    def to_s(io)
      return if @query.sql == ""
      io << %{\
        <fieldset>\
          <label><input type="checkbox" name="analyze" value="1"} << (@query.analyze ? " checked" : "") << %{>Analyze</label>\
          <br>\
          <button type="submit" name="tab" value="e">Update</button>\
        </fieldset>}
      res = @query.explain
      io << "<pre>" << res << "</pre>"
    rescue ex; HTML.sql_error io, ex
    end
  end

  struct QueryGraph
    def initialize(@req : HTTP::Request, @query : Query); end
    def self.id; 'g'; end
    def self.label; "Graph"; end
    def to_s(io)
      io << "<em>TODO</em>"
    end
  end

  struct QueryExport
    def initialize(@req : HTTP::Request, @query : Query); end
    def self.id; 'x'; end
    def self.label; "Export"; end
    def to_s(io)
      io << "<em>TODO</em>"
    end
  end

  struct QuerySave
    def initialize(@req : HTTP::Request, @query : Query); end
    def self.id; 's'; end
    def self.label; "Save"; end
    def to_s(io)
      io << "<em>TODO</em>"
    end
  end

  class Render
    def initialize(@req : HTTP::Request, @query : Query); end

    def header(io)
      # This will be more dynamic in the future. The second part at least.
      io << <<-HTML
      <header>
        <h1>SQLiaaS</h1>
        <menu>
          <li><a href="/">New</a></li>
          <li><a href="">Browse</a></li>
          <li><a href="">Explore</a></li>
          <li><a href="">About</a></li>
        </menu>
        <menu>
          <li>[anonymous]</li>
          <li><a href="">My queries</a></li>
        </menu>
      </header>
      HTML
    end

    def main(io)
      tabs = [QueryTable, QueryExplain, QueryGraph, QueryExport, QuerySave]
      tab = tabs.find(tabs[0]) {|t| t.id == @req.query_params["tab"]?.try(&.[0]?) }
      io << %{\
        <main>\
        <form>\
          <textarea placeholder="SQL goes here..." name="sql" \
              rows=} << (@query.input.count('\n')+1).clamp(10,20) <<
              ">" << HTML.esc(@query.input) << %{</textarea>\
          <nav>}
      tabs.each do |t|
        io << %{<button type="submit" class="tab} << (t == tab ? " sel" : "") << %{" name="tab" value="} << t.id << %{">}
        io << t.label << %{</button>}
        t.params.each do |p|
          io << %{<input type="hidden" name="#{p}" value="#{@req.query_params[p]}">} if @req.query_params[p]?
        end if t != tab && t.responds_to? :params
      end
      # TODO: "Copy & edit" button if this query is in view mode
      if tab.in?(QueryTable, QueryExplain, QueryGraph)
        io << %{<button type="submit" name="tab" value="} << tab.id << %{">Run</button>}
      end
      io << "</nav>"
      io << tab.new @req, @query
      io << %{\
        </form>
        </main>}
    end

    def to_s(io)
      io << %{\
        <!DOCTYPE html>\
        <html>\
        <head>\
          <link href="} << CSS_PATH << %{" rel="stylesheet">\
          <title>New query</title>\
        </head>\
        <body>}
      self.header io
      self.main io
      io << "</body></html>"
    end
  end
end


server = HTTP::Server.new do |ctx|
  req, res = ctx.request, ctx.response
  puts "[#{Time.local}] #{req.remote_address} #{req.method} #{req.path}"
  if req.path == CSS_PATH
    res.content_type = "text/css"
    res.headers["Cache-Control"] = "max-age=31536000"
    res.headers["Content-Encoding"] = "gzip"
    res.print CSS_BODY
  else
    db.using_connection do |conn|
      res.content_type = "text/html; charset=utf8"
      query = Query.new conn, req.query_params
      res << HTML::Render.new req, query
    end
  end
end

server.bind Conf::BIND
server.each_address {|a| puts "Listening on #{a}"}
server.listen
db.close
