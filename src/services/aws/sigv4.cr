require "http/headers"
require "openssl/hmac"
require "digest/sha256"

module App::Services::AWS
  # Minimal AWS Signature Version 4 implementation: header signing for JSON
  # service APIs (e.g. ECS) and query presigning for S3. Avoids pulling a full
  # AWS SDK (none is officially maintained for Crystal).
  class SigV4
    ALGORITHM = "AWS4-HMAC-SHA256"

    getter region : String
    getter access_key : String
    getter secret_key : String

    def initialize(@access_key : String, @secret_key : String, @region : String)
    end

    # RFC3986 percent-encoding as required by SigV4.
    def self.aws_encode(str : String, encode_slash : Bool = true) : String
      String.build do |io|
        str.each_byte do |byte|
          if (byte >= 'A'.ord && byte <= 'Z'.ord) ||
             (byte >= 'a'.ord && byte <= 'z'.ord) ||
             (byte >= '0'.ord && byte <= '9'.ord) ||
             byte == '-'.ord || byte == '_'.ord || byte == '.'.ord || byte == '~'.ord
            io << byte.chr
          elsif byte == '/'.ord && !encode_slash
            io << '/'
          else
            io << '%' << byte.to_s(16).upcase.rjust(2, '0')
          end
        end
      end
    end

    def self.sha256_hex(data : String) : String
      Digest::SHA256.hexdigest(data)
    end

    private def hmac(key : Bytes, data : String) : Bytes
      OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, key, data)
    end

    private def signing_key(date_stamp : String, service : String) : Bytes
      k_date = hmac("AWS4#{secret_key}".to_slice, date_stamp)
      k_region = hmac(k_date, region)
      k_service = hmac(k_region, service)
      hmac(k_service, "aws4_request")
    end

    # Sign a JSON POST to an AWS service (e.g. ECS) and return request headers.
    def signed_json_headers(service : String, host : String, target : String, body : String, now : Time = Time.utc) : HTTP::Headers
      now = now.to_utc
      amz_date = now.to_s("%Y%m%dT%H%M%SZ")
      date_stamp = now.to_s("%Y%m%d")

      payload_hash = SigV4.sha256_hex(body)
      canonical_headers = "content-type:application/x-amz-json-1.1\nhost:#{host}\nx-amz-date:#{amz_date}\nx-amz-target:#{target}\n"
      signed_headers = "content-type;host;x-amz-date;x-amz-target"
      canonical_request = ["POST", "/", "", canonical_headers, signed_headers, payload_hash].join("\n")

      credential_scope = "#{date_stamp}/#{region}/#{service}/aws4_request"
      string_to_sign = [ALGORITHM, amz_date, credential_scope, SigV4.sha256_hex(canonical_request)].join("\n")
      signature = hmac(signing_key(date_stamp, service), string_to_sign).hexstring

      authorization = "#{ALGORITHM} Credential=#{access_key}/#{credential_scope}, " \
                      "SignedHeaders=#{signed_headers}, Signature=#{signature}"

      HTTP::Headers{
        "Content-Type"  => "application/x-amz-json-1.1",
        "X-Amz-Date"    => amz_date,
        "X-Amz-Target"  => target,
        "Authorization" => authorization,
      }
    end

    # Presign a virtual-hosted-style S3 URL (method GET or PUT).
    def presign_s3(method : String, bucket : String, key : String, expires_seconds : Int32, now : Time = Time.utc) : String
      service = "s3"
      now = now.to_utc
      amz_date = now.to_s("%Y%m%dT%H%M%SZ")
      date_stamp = now.to_s("%Y%m%d")
      host = "#{bucket}.s3.#{region}.amazonaws.com"

      canonical_uri = "/" + key.split('/').map { |seg| SigV4.aws_encode(seg) }.join('/')
      credential_scope = "#{date_stamp}/#{region}/#{service}/aws4_request"

      query = {
        "X-Amz-Algorithm"     => ALGORITHM,
        "X-Amz-Credential"    => "#{access_key}/#{credential_scope}",
        "X-Amz-Date"          => amz_date,
        "X-Amz-Expires"       => expires_seconds.to_s,
        "X-Amz-SignedHeaders" => "host",
      }
      canonical_querystring = query.keys.sort!.map do |k|
        "#{SigV4.aws_encode(k)}=#{SigV4.aws_encode(query[k])}"
      end.join("&")

      canonical_headers = "host:#{host}\n"
      canonical_request = [method, canonical_uri, canonical_querystring, canonical_headers, "host", "UNSIGNED-PAYLOAD"].join("\n")
      string_to_sign = [ALGORITHM, amz_date, credential_scope, SigV4.sha256_hex(canonical_request)].join("\n")
      signature = hmac(signing_key(date_stamp, service), string_to_sign).hexstring

      "https://#{host}#{canonical_uri}?#{canonical_querystring}&X-Amz-Signature=#{signature}"
    end
  end
end
