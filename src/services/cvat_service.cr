require "cvat"
require "http/client"
require "json"
require "../models/cvat_connection"

module App::Services
  # Wraps the `cvat` shard for connecting to and listing CVAT projects, and adds
  # dataset-size inspection (used to size scratch storage and estimate cost),
  # which the shard does not yet expose.
  module CvatService
    Log = ::Log.for(self)

    # Heuristics for storage sizing (tunable via env).
    AVG_BYTES_PER_IMAGE = (ENV["CVAT_AVG_BYTES_PER_IMAGE"]? || 500_000).to_i64
    SAFETY_FACTOR       = (ENV["CVAT_STORAGE_SAFETY_FACTOR"]? || "2.0").to_f
    BASE_OVERHEAD_GB    = (ENV["CVAT_STORAGE_OVERHEAD_GB"]? || 5).to_i
    GIB                 = 1_073_741_824_i64

    struct DatasetEstimate
      include JSON::Serializable
      getter image_count : Int32
      getter task_count : Int32
      getter estimated_bytes : Int64
      getter estimated_storage_gb : Int32

      def initialize(@image_count, @task_count, @estimated_bytes, @estimated_storage_gb)
      end
    end

    # Build a `cvat` shard client for a connection (password auth path).
    def self.client(conn : App::Models::CvatConnection) : CVAT::Client
      CVAT.client(conn.base_uri, conn.username, conn.credential)
    end

    # Verify the connection works. Returns true on success, false otherwise.
    def self.test_connection(conn : App::Models::CvatConnection) : Bool
      auth_token(conn)
      true
    rescue ex
      Log.info(exception: ex) { "CVAT test connection failed for #{conn.id}" }
      false
    end

    # List projects visible to the connection, via the `cvat` shard when using
    # password auth, otherwise via the token API.
    def self.projects(conn : App::Models::CvatConnection) : Array(CVAT::Project)
      if conn.auth_kind.password?
        client(conn).projects
      else
        token_projects(conn)
      end
    end

    # Inspect a project's tasks to estimate dataset size and required scratch storage.
    def self.estimate(conn : App::Models::CvatConnection, project_id : Int64) : DatasetEstimate
      token = auth_token(conn)
      headers = HTTP::Headers{
        "Authorization" => "Token #{token}",
        "Accept"        => "application/vnd.cvat+json",
      }

      total_frames = 0
      task_count = 0
      url = "#{conn.base_url}/api/tasks?project_id=#{project_id}&page_size=100"

      loop do
        response = HTTP::Client.get(url, headers: headers)
        raise "Failed to list CVAT tasks (status #{response.status_code})" unless response.success?
        body = JSON.parse(response.body)

        body["results"].as_a.each do |task|
          task_count += 1
          total_frames += task["size"]?.try(&.as_i?) || 0
        end

        next_page = body["next"]?.try(&.as_s?)
        break unless next_page
        url = next_page
      end

      bytes = total_frames.to_i64 * AVG_BYTES_PER_IMAGE
      storage_gb = ((bytes.to_f * SAFETY_FACTOR) / GIB).ceil.to_i + BASE_OVERHEAD_GB
      DatasetEstimate.new(total_frames, task_count, bytes, storage_gb)
    end

    # Public: mint a CVAT auth token for handing to a generator container.
    def self.mint_token(conn : App::Models::CvatConnection) : String
      auth_token(conn)
    end

    # Returns a CVAT auth token, either logging in (password) or using the stored
    # token directly.
    private def self.auth_token(conn : App::Models::CvatConnection) : String
      return conn.credential if conn.auth_kind.token?

      payload = {"username" => conn.username, "password" => conn.credential}.to_json
      headers = HTTP::Headers{
        "Content-Type" => "application/json",
        "Accept"       => "application/vnd.cvat+json",
      }
      response = HTTP::Client.post("#{conn.base_url}/api/auth/login", headers: headers, body: payload)
      raise "CVAT login failed (status #{response.status_code})" unless response.success?
      JSON.parse(response.body)["key"].as_s
    end

    # Token-auth project listing (mirrors the shard's project shape).
    private def self.token_projects(conn : App::Models::CvatConnection) : Array(CVAT::Project)
      headers = HTTP::Headers{
        "Authorization" => "Token #{conn.credential}",
        "Accept"        => "application/vnd.cvat+json",
      }
      results = [] of CVAT::Project
      url = "#{conn.base_url}/api/projects?page_size=100"
      loop do
        response = HTTP::Client.get(url, headers: headers)
        raise "Failed to list CVAT projects (status #{response.status_code})" unless response.success?
        page = CVAT::PaginatedResponse(CVAT::Project).from_json(response.body)
        results.concat(page.results)
        nxt = page.next_page
        break unless nxt
        url = nxt
      end
      results
    end
  end
end
