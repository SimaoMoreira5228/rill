require "http/headers"
require "json"
require "set"
require "uri"

require "../errors"
require "../extractor"
require "../format"
require "../http_url"
require "../json_value"
require "../media"

module Rill::Extractors
  class Vimeo < Extractor
    DEFAULT_PLAYER_URL = "https://player.vimeo.com"
    VIDEO_PATH         = %r{\A(?:/(?:channels|groups|album|showcase)/[^/]+)?(?:/videos?)?/(\d+)(?:/([0-9a-f]{10}))?/?\z}
    PLAYER_PATH        = %r{\A/video/(\d+)/?\z}
    REVIEW_PATH        = %r{\A/[^/]+/review/\d+/[0-9a-f]{10}}
    ONDEMAND_PATH      = %r{\A/ondemand/}
    HASH_PATTERN       = /\A[0-9a-f]{10}\z/

    private record Target, id : String, hash : String?

    def initialize(@player_url : String = DEFAULT_PLAYER_URL)
      @player_url = @player_url.rstrip('/')
    end

    def name : String
      "vimeo"
    end

    def matches?(url : URI) : Bool
      return false unless url.scheme == "http" || url.scheme == "https"
      return false unless site_host?(url.host) || player_host?(url.host)

      !target_for(url).nil? || restricted?(url)
    end

    def extract(url : URI, client : HTTPClient) : Media
      if restricted?(url)
        raise MediaUnavailableError.new(
          url.to_s,
          "review, login and on-demand links are not supported",
        )
      end

      target = target_for(url)
      unless target
        raise UnsupportedUrlError.new(url.to_s)
      end

      config = fetch_config(client, url, target)
      video = config["video"]?.try(&.as_h?)
      unless video
        raise MediaUnavailableError.new(url.to_s, "player config has no video")
      end

      ensure_playable(url, config, video)

      formats = formats_from(client, config, video)
      if formats.empty?
        raise MediaUnavailableError.new(url.to_s, "no playable files were found")
      end

      owner = video["owner"]?.try(&.as_h?)

      Media.new(
        id: JsonValue.string(video["id"]?) || target.id,
        title: JsonValue.string(video["title"]?) || target.id,
        webpage_url: url,
        uploader: owner.try { |hash| JsonValue.string(hash["name"]?) },
        duration_seconds: JsonValue.seconds(video["duration"]?),
        thumbnail_url: thumbnail_for(video),
        extractor: name,
        formats: formats,
        is_live: live?(video),
      )
    end

    private def target_for(url : URI) : Target?
      path = url.path

      if player_host?(url.host)
        match = PLAYER_PATH.match(path)
        return nil unless match

        return Target.new(match[1], query_hash(url))
      end

      match = VIDEO_PATH.match(path)
      return nil unless match

      Target.new(match[1], match[2]? || query_hash(url))
    end

    private def query_hash(url : URI) : String?
      value = url.query_params["h"]?
      value if value && HASH_PATTERN.matches?(value)
    end

    private def restricted?(url : URI) : Bool
      return false unless site_host?(url.host)

      REVIEW_PATH.matches?(url.path) || ONDEMAND_PATH.matches?(url.path)
    end

    private def site_host?(host : String?) : Bool
      host = host.try(&.downcase)
      host == "vimeo.com" || host == "www.vimeo.com"
    end

    private def player_host?(host : String?) : Bool
      host.try(&.downcase) == "player.vimeo.com"
    end

    private def fetch_config(client : HTTPClient, url : URI, target : Target) : Hash(String, JSON::Any)
      config_url = "#{@player_url}/video/#{target.id}/config"
      if hash = target.hash
        config_url += "?h=#{hash}"
      end

      headers = HTTP::Headers.new
      headers["Referer"] = url.to_s
      body = client.get(URI.parse(config_url), headers).body

      JSON.parse(body).as_h
    rescue ex : HTTPError
      raise unavailable_for(url, ex)
    rescue JSON::ParseException | TypeCastError
      raise MediaUnavailableError.new(url.to_s, "player config is not valid JSON")
    end

    private def unavailable_for(url : URI, error : HTTPError) : Exception
      code = error.status.code
      body = error.response_body.downcase

      if body.includes?("password")
        MediaUnavailableError.new(url.to_s, "video is password protected")
      elsif code == 404 || code == 410
        MediaUnavailableError.new(url.to_s, "video was removed or does not exist (#{code})")
      elsif code == 401 || code == 403
        MediaUnavailableError.new(url.to_s, "video is private or restricted (#{code})")
      else
        error
      end
    end

    private def ensure_playable(
      url : URI,
      config : Hash(String, JSON::Any),
      video : Hash(String, JSON::Any),
    ) : Nil
      if JsonValue.integer(config["view"]?) == 4
        raise MediaUnavailableError.new(url.to_s, "video is password protected")
      end

      status = video["live_event"]?.try(&.as_h?).try { |event| JsonValue.string(event["status"]?) }
      if status == "pending" || status == "active"
        raise MediaUnavailableError.new(url.to_s, "live event has not started")
      end
    end

    private def live?(video : Hash(String, JSON::Any)) : Bool
      event = video["live_event"]?.try(&.as_h?)
      return false unless event

      JsonValue.string(event["status"]?) == "started"
    end

    private def formats_from(
      client : HTTPClient,
      config : Hash(String, JSON::Any),
      video : Hash(String, JSON::Any),
    ) : Array(Format)
      request = config["request"]?.try(&.as_h?)
      files = video["files"]?.try(&.as_h?) || request.try(&.["files"]?.try(&.as_h?))

      formats = [] of Format
      return formats unless files

      ids = Set(String).new
      append_progressive(formats, ids, files)
      append_manifests(formats, ids, client, files, "hls", FormatProtocol::Hls)
      append_manifests(formats, ids, client, files, "dash", FormatProtocol::Dash)

      formats
    end

    private def append_progressive(
      formats : Array(Format),
      ids : Set(String),
      files : Hash(String, JSON::Any),
    ) : Nil
      entries = files["progressive"]?.try(&.as_a?) || [] of JSON::Any

      entries.each_with_index do |entry_value, index|
        entry = entry_value.as_h?
        next unless entry

        url = HttpUrl.absolute(JsonValue.string(entry["url"]?))
        next unless url

        quality = JsonValue.string(entry["quality"]?) || (index + 1).to_s
        bitrate = JsonValue.integer(entry["bitrate"]?)

        formats << Format.new(
          format_id: unique_id(ids, "http-#{quality}"),
          url: url,
          kind: FormatKind::Combined,
          protocol: FormatProtocol::Http,
          container: "mp4",
          bitrate: bitrate && bitrate > 0 ? bitrate * 1000 : nil,
          width: JsonValue.dimension(entry["width"]?),
          height: JsonValue.dimension(entry["height"]?),
          fps: JsonValue.positive_number(entry["fps"]?),
        )
      end
    end

    private def append_manifests(
      formats : Array(Format),
      ids : Set(String),
      client : HTTPClient,
      files : Hash(String, JSON::Any),
      type : String,
      protocol : FormatProtocol,
    ) : Nil
      cdns = files[type]?.try(&.as_h?).try(&.["cdns"]?.try(&.as_h?))
      return unless cdns

      cdns.each do |cdn_name, cdn_value|
        cdn = cdn_value.as_h?
        next unless cdn

        manifest = JsonValue.string(cdn["url"]?)
        next unless manifest

        url = protocol.dash? ? dash_url(client, manifest) : HttpUrl.absolute(manifest)
        next unless url

        formats << Format.new(
          format_id: unique_id(ids, "#{type}-#{cdn_name}"),
          url: url,
          kind: FormatKind::Combined,
          protocol: protocol,
          note: cdn_name,
        )
      end
    end

    private def dash_url(client : HTTPClient, manifest : String) : URI?
      url = HttpUrl.absolute(manifest)
      return nil unless url

      if manifest.includes?("json=1")
        redirect = begin
          JSON.parse(client.get(url).body)["url"]?.try(&.as_s?)
        rescue Rill::Error | JSON::ParseException
          nil
        end

        url = HttpUrl.absolute(redirect) || url
      end

      HttpUrl.absolute(url.to_s.sub("/master.json", "/master.mpd"))
    end

    private def unique_id(ids : Set(String), candidate : String) : String
      id = candidate
      index = 2

      while ids.includes?(id)
        id = "#{candidate}-#{index}"
        index += 1
      end

      ids << id
      id
    end

    private def thumbnail_for(video : Hash(String, JSON::Any)) : URI?
      thumbs = video["thumbs"]?.try(&.as_h?)

      if thumbs
        best = thumbs.max_by? { |key, _| key.to_i? || 0 }
        found = best.try { |_, value| HttpUrl.absolute(JsonValue.string(value)) }
        return found if found
      end

      HttpUrl.absolute(JsonValue.string(video["thumbnail_url"]?))
    end
  end
end
