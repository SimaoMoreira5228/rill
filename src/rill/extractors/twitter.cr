require "json"
require "set"
require "uri"

require "../errors"
require "../extractor"
require "../format"
require "../http_url"
require "../json_value"
require "../media"
require "./hls"

module Rill::Extractors
  class Twitter < Extractor
    DEFAULT_BASE_URL = "https://cdn.syndication.twimg.com"
    STATUS_PATH      = %r{\A/(?:i/web/status|[^/]+/status|statuses)/(\d+)(?:/(?:video|photo)/(\d+))?/?\z}
    DIMENSIONS       = %r{/(\d+)x(\d+)/}
    SHORT_LINK       = %r{\s*https?://t\.co/\w+}
    TITLE_LIMIT      = 72
    DIGITS           = "0123456789abcdefghijklmnopqrstuvwxyz"

    def initialize(@base_url : String = DEFAULT_BASE_URL)
      @base_url = @base_url.rstrip('/')
    end

    def name : String
      "twitter"
    end

    def matches?(url : URI) : Bool
      return false unless url.scheme == "http" || url.scheme == "https"
      return false unless host?(url.host)

      !STATUS_PATH.match(url.path).nil?
    end

    def extract(url : URI, client : HTTPClient) : Media
      match = STATUS_PATH.match(url.path)
      unless match
        raise UnsupportedUrlError.new(url.to_s)
      end

      status_id = match[1]
      index = (match[2]? || "1").to_i
      status = fetch_status(client, status_id, url)
      media = video_media(status, index, url)
      formats = formats_from(media, client)
      if formats.empty?
        raise MediaUnavailableError.new(url.to_s, "no playable variants were found")
      end

      user = status["user"]?.try(&.as_h?) || {} of String => JSON::Any
      uploader = JsonValue.string(user["name"]?)
      video_info = media["video_info"].as_h
      thumbnail = JsonValue.string(media["media_url_https"]?)

      Media.new(
        id: status_id,
        title: title_for(status, uploader, status_id),
        description: text_for(status),
        webpage_url: url,
        uploader: uploader,
        duration_seconds: duration_for(video_info),
        thumbnail_url: thumbnail ? HttpUrl.absolute(thumbnail) : nil,
        upload_date: upload_date_for(status),
        extractor: name,
        formats: formats,
      )
    end

    private def host?(host : String?) : Bool
      case host.try(&.downcase)
      when "twitter.com", "www.twitter.com", "mobile.twitter.com",
           "x.com", "www.x.com", "mobile.x.com"
        true
      else
        false
      end
    end

    private def fetch_status(client : HTTPClient, status_id : String, url : URI) : Hash(String, JSON::Any)
      query = URI::Params.encode({"id" => status_id, "token" => syndication_token(status_id)})
      endpoint = URI.parse("#{@base_url}/tweet-result?#{query}")
      headers = HTTP::Headers{"User-Agent" => "Googlebot"}
      body = client.get(endpoint, headers).body

      status = begin
        JSON.parse(body).as_h?
      rescue JSON::ParseException
        nil
      end

      if status.nil? || status.empty?
        raise MediaUnavailableError.new(url.to_s, "post was not found or has been deleted")
      end

      if status["__typename"]?.try(&.as_s?) == "TweetTombstone"
        raise MediaUnavailableError.new(url.to_s, tombstone_reason(status))
      end

      status
    rescue ex : HTTPError
      if ex.status.code == 404 || ex.status.code == 410
        raise MediaUnavailableError.new(url.to_s, "post is unavailable (#{ex.status.code})")
      end

      raise ex
    end

    private def tombstone_reason(status : Hash(String, JSON::Any)) : String
      text = status["tombstone"]?.try(&.["text"]?).try(&.["text"]?).try(&.as_s?)
      text = text.try(&.sub(/\.\s*Learn more\z/, "").strip)

      text.nil? || text.empty? ? "post is unavailable" : text
    end

    # NOTE: the endpoint only checks that a token is present, so this
    # approximates the web client's base-36 token instead of matching it digit for digit.
    private def syndication_token(status_id : String) : String
      value = status_id.to_f64 / 1e15 * Math::PI
      integer = value.floor
      fraction = value - integer
      digits = String.build do |io|
        io << integer.to_i64.to_s(36)

        12.times do
          fraction *= 36
          digit = fraction.floor.to_i
          io << DIGITS[digit]
          fraction -= digit
        end
      end

      token = digits.delete('0')
      token.empty? ? "1" : token
    end

    private def video_media(status : Hash(String, JSON::Any), index : Int32, url : URI) : Hash(String, JSON::Any)
      videos = videos_in(status)
      if videos.empty?
        if quoted = status["quoted_tweet"]?.try(&.as_h?)
          videos = videos_in(quoted)
        end
      end

      if videos.empty?
        raise MediaUnavailableError.new(url.to_s, "post has no video")
      end

      video = index > 0 ? videos[index - 1]? : nil
      unless video
        raise MediaUnavailableError.new(url.to_s, "post has no video number #{index}")
      end

      video
    end

    private def videos_in(status : Hash(String, JSON::Any)) : Array(Hash(String, JSON::Any))
      details = status["mediaDetails"]?.try(&.as_a?) || [] of JSON::Any

      details.compact_map do |detail|
        hash = detail.as_h?
        hash if hash && hash["video_info"]?.try(&.as_h?)
      end
    end

    private def formats_from(media : Hash(String, JSON::Any), client : HTTPClient) : Array(Format)
      variants = media["video_info"].as_h["variants"]?.try(&.as_a?) || [] of JSON::Any
      formats = [] of Format
      seen = Set(String).new

      variants.each do |variant|
        entry = variant.as_h?
        next unless entry

        text = JsonValue.string(entry["url"]?)
        next unless text

        url = HttpUrl.absolute(text)
        next unless url
        next unless seen.add?(url.to_s)

        if url.path.ends_with?(".m3u8")
          formats.concat(Hls.new.extract(url, client).formats)
        else
          formats << http_format(url, entry)
        end
      end

      formats
    end

    private def http_format(url : URI, entry : Hash(String, JSON::Any)) : Format
      bitrate = JsonValue.integer(entry["bitrate"]?)
      bitrate = nil if bitrate && bitrate <= 0
      dimensions = DIMENSIONS.match(url.path)
      suffix = bitrate ? (bitrate // 1000).to_s : "0"

      Format.new(
        format_id: "http-#{suffix}",
        url: url,
        kind: FormatKind::Combined,
        protocol: FormatProtocol::Http,
        container: "mp4",
        bitrate: bitrate,
        width: dimensions.try(&.[1].to_i),
        height: dimensions.try(&.[2].to_i),
      )
    end

    private def duration_for(video_info : Hash(String, JSON::Any)) : Float64?
      millis = JsonValue.number(video_info["duration_millis"]?)
      millis ? millis / 1000.0 : nil
    end

    private def upload_date_for(status : Hash(String, JSON::Any)) : String?
      created = JsonValue.string(status["created_at"]?)
      return nil unless created

      match = /\A(\d{4})-(\d{2})-(\d{2})T/.match(created)
      match ? "#{match[1]}#{match[2]}#{match[3]}" : nil
    end

    private def text_for(status : Hash(String, JSON::Any)) : String?
      text = JsonValue.string(status["full_text"]?) || JsonValue.string(status["text"]?)
      text.try(&.gsub('\n', ' '))
    end

    private def title_for(status : Hash(String, JSON::Any), uploader : String?, status_id : String) : String
      text = (text_for(status) || "").gsub(SHORT_LINK, "").strip
      text = text[0, TITLE_LIMIT - 1] + "…" if text.size > TITLE_LIMIT

      if uploader && !text.empty?
        "#{uploader} - #{text}"
      elsif uploader
        uploader
      else
        text.empty? ? status_id : text
      end
    end
  end
end
