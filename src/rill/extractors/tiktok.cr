require "http/headers"
require "json"
require "set"
require "uri"

require "../errors"
require "../extractor"
require "../format"
require "../http_client"
require "../http_url"
require "../json_value"
require "../media"

module Rill::Extractors
  class TikTok < Extractor
    DEFAULT_BASE_URL = "https://www.tiktok.com"
    SHORT_USER_AGENT = "facebookexternalhit/1.1"
    VIDEO_PATH       = %r{\A/@([\w.\-]*)/video/(\d+)/?\z}
    PHOTO_PATH       = %r{\A/@[\w.\-]*/photo/\d+/?\z}
    SHORT_PATH       = %r{\A/\w+/?\z}
    TOKEN_PATH       = %r{\A/t/\w+/?\z}
    REHYDRATION      = %r{<script[^>]+\bid="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>(.*?)</script>}m
    URL_KEY          = /v[^_]+_(?<codec>[^_]+)_(?<res>\d+)p_(?<bitrate>\d+)/
    TITLE_LIMIT      = 72

    def initialize(@base_url : String = DEFAULT_BASE_URL)
      @base_url = @base_url.rstrip('/')
    end

    def name : String
      "tiktok"
    end

    def matches?(url : URI) : Bool
      return false unless url.scheme == "http" || url.scheme == "https"

      host = url.host.try(&.downcase)
      path = url.path

      case host
      when "tiktok.com", "www.tiktok.com", "m.tiktok.com"
        VIDEO_PATH.matches?(path) || PHOTO_PATH.matches?(path) || TOKEN_PATH.matches?(path)
      when "vm.tiktok.com", "vt.tiktok.com"
        SHORT_PATH.matches?(path)
      else
        false
      end
    end

    def extract(url : URI, client : HTTPClient) : Media
      if PHOTO_PATH.match(url.path)
        raise MediaUnavailableError.new(url.to_s, "photo posts are not supported")
      end

      if VIDEO_PATH.match(url.path)
        return extract_video(url, client)
      end

      unless short_link?(url)
        raise UnsupportedUrlError.new(url.to_s)
      end

      resolved = resolve_short_link(url, client)
      if PHOTO_PATH.match(resolved.path)
        raise MediaUnavailableError.new(url.to_s, "photo posts are not supported")
      end

      unless VIDEO_PATH.match(resolved.path)
        raise MediaUnavailableError.new(url.to_s, "short link does not lead to a video")
      end

      extract_video(resolved, client)
    end

    private def short_link?(url : URI) : Bool
      host = url.host.try(&.downcase)
      return true if host == "vm.tiktok.com" || host == "vt.tiktok.com"

      TOKEN_PATH.matches?(url.path)
    end

    private def resolve_short_link(url : URI, client : HTTPClient) : URI
      headers = HTTP::Headers{"User-Agent" => SHORT_USER_AGENT}
      client.head(url, headers).url
    rescue ex : HTTPError
      raise MediaUnavailableError.new(url.to_s, "short link is unavailable (#{ex.status.code})")
    end

    private def extract_video(url : URI, client : HTTPClient) : Media
      match = VIDEO_PATH.match(url.path).not_nil!
      user = match[1].empty? ? "_" : match[1]
      video_id = match[2]
      page_url = URI.parse("#{@base_url}/@#{user}/video/#{video_id}")

      body = fetch(client, page_url, url)
      detail = detail_for(body, url)
      status = JsonValue.integer(detail["statusCode"]?) || 0_i64
      raise_for_status(status, detail, url)

      item = detail["itemInfo"]?.try(&.["itemStruct"]?).try(&.as_h?)
      video = item.try(&.["video"]?).try(&.as_h?)
      unless item && video
        raise MediaUnavailableError.new(url.to_s, "post data is missing or requires login")
      end

      headers = request_headers(client, page_url)
      formats = formats_from(item, video, headers)
      if formats.empty?
        raise MediaUnavailableError.new(url.to_s, "no playable formats were found")
      end

      description = JsonValue.string(item["desc"]?)

      Media.new(
        id: video_id,
        title: title_for(description, video_id),
        description: description,
        webpage_url: page_url,
        uploader: item["author"]?.try(&.["uniqueId"]?).try { |value| JsonValue.string(value) },
        duration_seconds: JsonValue.positive_number(video["duration"]?),
        thumbnail_url: thumbnail_for(video),
        upload_date: upload_date_for(item),
        extractor: name,
        formats: formats,
      )
    end

    private def fetch(client : HTTPClient, page_url : URI, original_url : URI) : String
      client.get(page_url).body
    rescue ex : HTTPError
      if ex.status.code == 404 || ex.status.code == 410
        raise MediaUnavailableError.new(original_url.to_s, "post is unavailable (#{ex.status.code})")
      end

      raise ex
    end

    private def detail_for(body : String, url : URI) : Hash(String, JSON::Any)
      match = REHYDRATION.match(body)
      unless match
        raise MediaUnavailableError.new(url.to_s, "page has no rehydration data (login or challenge page)")
      end

      scope = JSON.parse(match[1])["__DEFAULT_SCOPE__"]?
      detail = scope.try(&.["webapp.video-detail"]?).try(&.as_h?)
      unless detail
        raise MediaUnavailableError.new(url.to_s, "page has no video detail")
      end

      detail
    rescue JSON::ParseException
      raise InvalidExtractionError.new(url.to_s, "rehydration data is not valid JSON")
    end

    private def raise_for_status(status : Int64, detail : Hash(String, JSON::Any), url : URI) : Nil
      case status
      when 0
        return
      when 10216, 10222
        raise MediaUnavailableError.new(url.to_s, "post is private and requires an authorized login")
      when 10204
        raise MediaUnavailableError.new(url.to_s, "post is not available from this IP address or region")
      else
        message = JsonValue.string(detail["statusMsg"]?)
        reason = "post is not available (status #{status})"
        reason += ": #{message}" if message && !message.empty?
        raise MediaUnavailableError.new(url.to_s, reason)
      end
    end

    private def request_headers(client : HTTPClient, page_url : URI) : HTTP::Headers
      headers = HTTP::Headers.new
      headers["Referer"] = page_url.to_s

      cookies = client.cookies.cookies_for(page_url)
      unless cookies.empty?
        headers["Cookie"] = cookies.map(&.to_cookie_header).join("; ")
      end

      headers
    end

    private def formats_from(
      item : Hash(String, JSON::Any),
      video : Hash(String, JSON::Any),
      headers : HTTP::Headers,
    ) : Array(Format)
      formats = [] of Format
      seen_urls = Set(String).new
      seen_ids = Set(String).new
      width = JsonValue.dimension(video["width"]?)
      height = JsonValue.dimension(video["height"]?)

      video["bitrateInfo"]?.try(&.as_a?).try do |entries|
        entries.each do |entry|
          append_bitrate_entry(formats, seen_urls, seen_ids, entry, width, height, headers)
        end
      end

      if play_url = http_url(JsonValue.string(video["playAddr"]?))
        append_video(formats, seen_urls, seen_ids, "play", play_url, headers, width: width, height: height)
      end

      if download_url = http_url(JsonValue.string(video["downloadAddr"]?))
        append_video(formats, seen_urls, seen_ids, "download", download_url, headers, note: "watermarked")
      end

      audio_url = item["music"]?.try(&.["playUrl"]?).try { |value| http_url(JsonValue.string(value)) }
      append_audio(formats, seen_urls, seen_ids, audio_url, headers) if audio_url

      formats
    end

    private def append_bitrate_entry(
      formats : Array(Format),
      seen_urls : Set(String),
      seen_ids : Set(String),
      entry : JSON::Any,
      width : Int32?,
      height : Int32?,
      headers : HTTP::Headers,
    ) : Nil
      address = entry["PlayAddr"]?
      return unless address

      key = URL_KEY.match(JsonValue.string(address["UrlKey"]?) || "")
      return unless key

      codec = key["codec"]
      return if codec == "bytevc2"

      resolution = key["res"].to_i
      video_codec = codec == "bytevc1" ? "h265" : codec
      format_id = "#{video_codec}_#{resolution}p_#{key["bitrate"]}"
      size = dimensions_for(resolution, width, height)
      urls = address["UrlList"]?.try(&.as_a?) || [] of JSON::Any

      urls.each do |value|
        url = http_url(value.as_s?)
        next unless url

        append_video(
          formats, seen_urls, seen_ids, format_id, url, headers,
          width: size[0], height: size[1],
          codec: video_codec,
          bitrate: JsonValue.integer(entry["Bitrate"]?) || key["bitrate"].to_i64?,
          filesize: JsonValue.integer(address["DataSize"]?)
        )
      end
    end

    private def dimensions_for(resolution : Int32, width : Int32?, height : Int32?) : Tuple(Int32?, Int32?)
      dimension = resolution == 540 ? 576 : resolution
      ratio = width && height ? width.to_f / height : 0.5625

      if ratio < 1
        tall = (dimension / ratio).to_i
        {dimension, tall - (tall % 2)}
      else
        wide = (dimension * ratio).to_i
        {wide + (wide % 2), dimension}
      end
    end

    private def append_video(
      formats : Array(Format),
      seen_urls : Set(String),
      seen_ids : Set(String),
      format_id : String,
      url : URI,
      headers : HTTP::Headers,
      width : Int32? = nil,
      height : Int32? = nil,
      codec : String? = "h264",
      bitrate : Int64? = nil,
      filesize : Int64? = nil,
      note : String? = nil,
    ) : Nil
      return if url.host == "www.tiktok.com"
      return unless seen_urls.add?(url.to_s)

      unique_id = unique_id(seen_ids, format_id)
      seen_ids << unique_id

      format = Format.new(
        format_id: unique_id,
        url: url,
        kind: FormatKind::Combined,
        protocol: FormatProtocol::Http,
        container: "mp4",
        bitrate: bitrate,
        video_codec: codec,
        audio_codec: "aac",
        width: width,
        height: height,
        filesize: filesize,
        note: note,
        headers: headers,
      )

      formats << format
    end

    private def append_audio(
      formats : Array(Format),
      seen_urls : Set(String),
      seen_ids : Set(String),
      url : URI,
      headers : HTTP::Headers,
    ) : Nil
      return unless seen_urls.add?(url.to_s)

      mp3 = url.query.to_s.includes?("mime_type=audio_mpeg")
      format_id = unique_id(seen_ids, "audio")
      seen_ids << format_id

      formats << Format.new(
        format_id: format_id,
        url: url,
        kind: FormatKind::Audio,
        protocol: FormatProtocol::Http,
        container: mp3 ? "mp3" : "m4a",
        audio_codec: mp3 ? "mp3" : "aac",
        note: "music track",
        headers: headers,
      )
    end

    private def unique_id(seen_ids : Set(String), candidate : String) : String
      return candidate unless seen_ids.includes?(candidate)

      index = 2
      while seen_ids.includes?("#{candidate}-#{index}")
        index += 1
      end

      "#{candidate}-#{index}"
    end

    private def http_url(value : String?) : URI?
      return nil if value.nil? || value.empty?

      HttpUrl.absolute(value.starts_with?("//") ? "https:#{value}" : value)
    end

    private def title_for(description : String?, video_id : String) : String
      text = description.try(&.strip)
      return video_id if text.nil? || text.empty?

      text.size > TITLE_LIMIT ? "#{text[0, TITLE_LIMIT - 1]}…" : text
    end

    private def thumbnail_for(video : Hash(String, JSON::Any)) : URI?
      ["cover", "originCover", "dynamicCover"].each do |key|
        if url = http_url(JsonValue.string(video[key]?))
          return url
        end
      end

      nil
    end

    private def upload_date_for(item : Hash(String, JSON::Any)) : String?
      seconds = JsonValue.integer(item["createTime"]?)
      return nil unless seconds && seconds > 0

      Time.unix(seconds).to_utc.to_s("%Y-%m-%d")
    end
  end
end
