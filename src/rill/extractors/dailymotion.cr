require "http/headers"
require "http/params"
require "json"
require "uri"

require "../errors"
require "../extractor"
require "../format"
require "../http_url"
require "../json_value"
require "../media"
require "./hls"

module Rill::Extractors
  class Dailymotion < Extractor
    DEFAULT_API_BASE  = "https://graphql.api.dailymotion.com"
    DEFAULT_SITE_BASE = "https://www.dailymotion.com"
    CLIENT_ID         = "f1a362d288c1b98099c7"
    CLIENT_SECRET     = "eea605b96e01c796ff369935357eca920c5da4c5"
    HOST_PATTERN      = /\A(?:(?:(?:www|touch|geo)\.)?dailymotion\.[a-z]{2,3}|(?:www\.)?lequipe\.fr)\z/
    VIDEO_PATH        = %r{\A/(?:swf/(?!video)|(?:(?:crawler|embed|swf)/)?video/)([^/?_&\#]+)}
    PLAYER_PATH       = %r{\A/player(?:/[\da-z]+)?\.html\z}
    VIDEO_ID          = /\A[0-9A-Za-z]+\z/
    H264_PATH         = %r{/H264-(\d+)x(\d+)(?:-(60)/)?}
    HLS_TYPE          = "application/x-mpegURL"
    MANIFEST_TYPE     = "application/vnd.lumberjack.manifest"
    GEO_ERROR_CODE    = "DM007"

    def initialize(
      @api_base : String = DEFAULT_API_BASE,
      @site_base : String = DEFAULT_SITE_BASE,
    )
      @api_base = @api_base.rstrip('/')
      @site_base = @site_base.rstrip('/')
    end

    def name : String
      "dailymotion"
    end

    def matches?(url : URI) : Bool
      return false unless url.scheme == "http" || url.scheme == "https"

      !identifier_for(url).nil?
    end

    def extract(url : URI, client : HTTPClient) : Media
      video_id = identifier_for(url)
      unless video_id
        raise UnsupportedUrlError.new(url.to_s)
      end

      token = access_token(client, url)
      media = media_data(client, token, video_id, url)
      xid = JsonValue.string(media["xid"]?) || video_id

      metadata = player_metadata(client, xid, url)
      raise_player_error(metadata, media, url)

      title = JsonValue.string(metadata["title"]?)
      unless title
        raise MediaUnavailableError.new(url.to_s, "metadata has no title")
      end

      formats = formats_from(metadata, client, url)
      if formats.empty?
        raise MediaUnavailableError.new(url.to_s, "no playable qualities were found")
      end

      Media.new(
        id: xid,
        title: title,
        description: JsonValue.string(media["description"]?),
        webpage_url: url,
        uploader: uploader_for(metadata),
        duration_seconds: JsonValue.positive_number(metadata["duration"]?),
        thumbnail_url: thumbnail_for(metadata),
        upload_date: upload_date_for(metadata),
        extractor: name,
        formats: formats,
        is_live: media["isOnAir"]?.try(&.as_bool?) || false,
      )
    end

    private def identifier_for(url : URI) : String?
      host = url.host.try(&.downcase)
      return nil unless host

      path = url.path
      return valid_identifier(path.lchop('/').rstrip('/')) if host == "dai.ly"
      return nil unless HOST_PATTERN.matches?(host)

      if match = VIDEO_PATH.match(path)
        return valid_identifier(match[1])
      end

      return nil unless PLAYER_PATH.matches?(path)

      valid_identifier(HTTP::Params.parse(url.query || "")["video"]?)
    end

    private def valid_identifier(value : String?) : String?
      return nil unless value

      VIDEO_ID.matches?(value) ? value : nil
    end

    private def access_token(client : HTTPClient, url : URI) : String
      form = HTTP::Params.encode({
        "client_id"     => CLIENT_ID,
        "client_secret" => CLIENT_SECRET,
        "grant_type"    => "client_credentials",
      })
      headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
      response = client.post(URI.parse("#{@api_base}/oauth/token"), form, headers)
      payload = parse_object(response.body, url)

      token = JsonValue.string(payload["access_token"]?)
      unless token
        raise MediaUnavailableError.new(url.to_s, "no access token was issued")
      end

      token
    rescue ex : HTTPError
      if ex.status.code == 400
        raise MediaUnavailableError.new(url.to_s, "access token request was rejected")
      end

      raise ex
    end

    private def media_data(
      client : HTTPClient,
      token : String,
      video_id : String,
      url : URI,
    ) : Hash(String, JSON::Any)
      headers = HTTP::Headers{
        "Authorization" => "Bearer #{token}",
        "Origin"        => DEFAULT_SITE_BASE,
      }
      response = client.post(URI.parse("#{@api_base}/"), query_body(video_id), headers)
      payload = parse_object(response.body, url)

      media = payload["data"]?.try(&.as_h?).try(&.["media"]?).try(&.as_h?)
      return media if media

      first_error = payload["errors"]?.try(&.as_a?).try(&.first?).try(&.as_h?)
      message = first_error.try { |error| JsonValue.string(error["message"]?) }
      raise MediaUnavailableError.new(url.to_s, message || "video does not exist")
    end

    private def query_body(video_id : String) : String
      query = <<-GRAPHQL
        {
          media(xid: #{video_id.to_json}) {
            ... on Video {
              description
              geoblockedCountries { allowed }
              xid
            }
            ... on Live {
              description
              geoblockedCountries { allowed }
              xid
              isOnAir
            }
          }
        }
        GRAPHQL

      {query: query}.to_json
    end

    private def player_metadata(
      client : HTTPClient,
      xid : String,
      url : URI,
    ) : Hash(String, JSON::Any)
      path = "/player/metadata/video/#{URI.encode_path_segment(xid)}"
      metadata_url = URI.parse("#{@site_base}#{path}?app=com.dailymotion.neon")

      parse_object(client.get(metadata_url).body, url)
    rescue ex : HTTPError
      if ex.status.code == 404 || ex.status.code == 410
        raise MediaUnavailableError.new(url.to_s, "video is unavailable (#{ex.status.code})")
      end

      raise ex
    end

    private def raise_player_error(
      metadata : Hash(String, JSON::Any),
      media : Hash(String, JSON::Any),
      url : URI,
    ) : Nil
      error = metadata["error"]?.try(&.as_h?)
      return unless error

      message = JsonValue.string(error["title"]?) ||
                JsonValue.string(error["raw_message"]?) ||
                "playback refused"

      if JsonValue.string(error["code"]?) == GEO_ERROR_CODE
        countries = allowed_countries(media)
        suffix = countries.empty? ? "" : " (allowed in #{countries.join(", ")})"
        raise MediaUnavailableError.new(url.to_s, "geo-restricted: #{message}#{suffix}")
      end

      raise MediaUnavailableError.new(url.to_s, message)
    end

    private def allowed_countries(media : Hash(String, JSON::Any)) : Array(String)
      blocked = media["geoblockedCountries"]?.try(&.as_h?)
      allowed = blocked.try(&.["allowed"]?).try(&.as_a?)
      allowed ? allowed.compact_map(&.as_s?) : [] of String
    end

    private def formats_from(
      metadata : Hash(String, JSON::Any),
      client : HTTPClient,
      url : URI,
    ) : Array(Format)
      formats = [] of Format
      qualities = metadata["qualities"]?.try(&.as_h?)
      return formats unless qualities

      hls_seen = false

      qualities.each do |quality, entries_value|
        entries = entries_value.as_a? || [] of JSON::Any

        entries.each do |entry|
          entry_hash = entry.as_h?
          next unless entry_hash

          media_url = JsonValue.string(entry_hash["url"]?).try(&.split('#').first)
          next unless media_url

          type = JsonValue.string(entry_hash["type"]?)
          next if type == MANIFEST_TYPE

          if type == HLS_TYPE
            next if hls_seen

            hls_seen = true
            formats.concat(hls_formats(media_url, client, url))
          elsif format = http_format(media_url, quality)
            formats << format
          end
        end
      end

      formats
    end

    private def hls_formats(media_url : String, client : HTTPClient, url : URI) : Array(Format)
      manifest_url = HttpUrl.absolute(media_url)
      return [] of Format unless manifest_url

      Extractors::Hls.new.extract(manifest_url, client).formats
    rescue ex : HTTPError
      raise MediaUnavailableError.new(url.to_s, "HLS manifest request failed (#{ex.status.code})")
    end

    private def http_format(media_url : String, quality : String) : Format?
      parsed = HttpUrl.absolute(media_url)
      return nil unless parsed

      width = nil
      height = nil
      fps = quality.ends_with?("@60") ? 60.0 : nil

      if match = H264_PATH.match(media_url)
        width = match[1].to_i?
        height = match[2].to_i?
        fps = 60.0 if match[3]?
      end

      Format.new(
        format_id: "http-#{quality}",
        url: parsed,
        kind: FormatKind::Combined,
        protocol: FormatProtocol::Http,
        container: "mp4",
        width: width,
        height: height,
        fps: fps,
      )
    end

    private def uploader_for(metadata : Hash(String, JSON::Any)) : String?
      owner = metadata["owner"]?.try(&.as_h?)
      owner.try { |hash| JsonValue.string(hash["screenname"]?) }
    end

    private def thumbnail_for(metadata : Hash(String, JSON::Any)) : URI?
      {"posters", "thumbnails"}.each do |key|
        entries = metadata[key]?.try(&.as_h?)
        next unless entries

        best = entries.max_by? { |height, _| height.to_i? || 0 }
        next unless best

        thumbnail = HttpUrl.absolute(JsonValue.string(best[1]))
        return thumbnail if thumbnail
      end

      nil
    end

    private def upload_date_for(metadata : Hash(String, JSON::Any)) : String?
      created = JsonValue.integer(metadata["created_time"]?)
      return nil unless created && created > 0

      Time.unix(created).to_s("%F")
    end

    private def parse_object(body : String, url : URI) : Hash(String, JSON::Any)
      payload = JSON.parse(body).as_h?
      unless payload
        raise MediaUnavailableError.new(url.to_s, "response is not a JSON object")
      end

      payload
    rescue JSON::ParseException
      raise MediaUnavailableError.new(url.to_s, "response is not valid JSON")
    end
  end
end
