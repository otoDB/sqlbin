# SPDX-FileCopyrightText: Yoran Heling <projects@yorhel.nl>
# SPDX-License-Identifier: AGPL-3.0-only
require "ini"
require "db"
require "pg"
require "ecr"
require "json"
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
    getter input, sql, columns, error

    @input = ""
    @sql = ""
    @columns = [] of String
    @error : (String | Nil) = nil

    def initialize
    end

    def initialize(db, params : URI::Params)
        @input = params["sql"]
        @sql = @input.strip.gsub(/;$/, "") # Not very reliable, won't catch ';-- comment here'
        self.analyze db if @sql
    end

    # Grab the column names by running the query with a LIMIT 0.
    # Alternatives I've considered:
    # - EXPLAIN (VERBOSE): includes the column *expressions*, not their names/aliases.
    #   Does include cost and row estimates though, still might be useful.
    # - CREATE TEMPORARY VIEW: slower, prolly can't handle duplicate names, may have other limitations
    # - PREPARE + pg_prepared_statements: gives result *types* in version 16+, still no names
    # Why do I need the column names at all? See execute().
    def analyze(db)
        q = db.query "SELECT * FROM (#{@sql}\n) x LIMIT 0"
        @columns = q.column_names
        # (Can also grab column_type to special-case some common types)
        q.close
    rescue ex
        @error = ex.message
    end

    # Run the query and return a ResultSet.
    # The column names of the ResultSet should be ignored, use @columns instead.
    #
    # We have to cast the query columns to 'text' because crystal-pg uses the
    # binary protocol to fetch rows, which means formatting the results has
    # become our responsibility instead of Postgres', even though we can't
    # possibly be expected to do that for every possible type.
    # TODO: Find a way to use the text protocol instead?
    def execute(db)
        sql = String.build do |str|
            str << "SELECT"
            @columns.each_with_index do |c, i|
                str << "," if i > 0
                str << " col_#{i}::text"
            end
            str << " FROM (#{@sql}\n) x ("
            @columns.each_index do |i|
                str << "," if i > 0
                str << " col_#{i}"
            end
            str << ")"
        end
        db.query sql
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
        res.content_type = "text/html; charset=utf8"
        query = req.method == "POST" ? Query.new db, req.form_params : Query.new
        ECR.embed "html.ecr", res
    end
end

server.bind Conf::BIND
server.each_address {|a| puts "Listening on #{a}"}
server.listen
db.close
