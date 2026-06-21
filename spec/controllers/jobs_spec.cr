require "../spec_helper"

# Controller-level coverage for App::GenerationJobs
# (/organizations/:org_id/jobs ...). Exercises auth/authorization, routing and
# serialization, the JobService delegation error paths, and the create→estimate
# happy path against a local CVAT stub server. Post-payment lifecycle internals
# are covered by spec/services/job_lifecycle_spec.cr.
module JobsControllerSpec
  extend self

  def make_user(email : String) : App::Models::User
    user = App::Models::User.new
    user.name = "Test User"
    user.email = email
    user.password = "password123"
    user.save!
    user
  end

  def make_org(owner : App::Models::User, permission : App::Permissions = App::Permissions::Admin) : App::Models::Organization
    org = App::Models::Organization.new
    org.name = "Test Org"
    org.owner_id = owner.id
    org.save!
    org.add(owner, permission)
    org
  end

  def make_profile : App::Models::DeviceProfile
    profile = App::Models::DeviceProfile.new
    profile.key = "imx500"
    profile.name = "Sony IMX500"
    profile.output_format = "rpk"
    profile.default_instance_type = "g4dn.xlarge"
    profile.published = true
    profile.save!
    profile
  end

  def make_image(profile : App::Models::DeviceProfile, org_id : UUID? = nil, enabled : Bool = true) : App::Models::DockerImage
    image = App::Models::DockerImage.new
    image.organization_id = org_id # nil => global
    image.device_profile_id = profile.id
    image.name = "cvat-to-imx500"
    image.image_ref = "registry.example.com/cvat-to-imx500:latest"
    image.default_instance_type = "g4dn.xlarge"
    image.enabled = enabled
    image.save!
    image
  end

  def make_connection(org : App::Models::Organization, base_url : String = "https://cvat.example.com") : App::Models::CvatConnection
    conn = App::Models::CvatConnection.new
    conn.organization_id = org.id
    conn.name = "Primary CVAT"
    conn.base_url = base_url
    conn.username = "robot"
    conn.auth_kind = App::Models::CvatConnection::AuthKind::Token
    conn.credential = "secret-cvat-token"
    conn.save!
    conn
  end

  def make_pricing
    pricing = App::Models::InstancePricing.new
    pricing.compute_provider = App::COMPUTE_PROVIDER
    pricing.region = App::AWS_REGION
    pricing.instance_type = "g4dn.xlarge"
    pricing.price_cents_per_hour = 100_i64
    pricing.margin_multiplier = 1.4
    pricing.save!
    pricing
  end

  def make_job(org, conn, image, state : App::Models::GenerationJob::State) : App::Models::GenerationJob
    job = App::Models::GenerationJob.new(
      organization_id: org.id,
      created_by: org.owner_id,
      cvat_connection_id: conn.id,
      cvat_project_id: 42_i64,
      docker_image_id: image.id,
      instance_type: "g4dn.xlarge",
      compute_provider: App::COMPUTE_PROVIDER,
      state: state,
    )
    job.estimated_storage_gb = 1
    job.estimated_cost_cents = 140_i64
    job.save!
    job
  end

  def login(client, user : App::Models::User) : String
    res = client.post("/auth/login",
      body: "email=#{user.email}&password=password123",
      headers: HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"})
    cookie = res.headers["Set-Cookie"]?
    raise "Login failed - no session cookie" unless cookie
    cookie
  end

  def auth_headers(cookie : String, json : Bool = false) : HTTP::Headers
    headers = HTTP::Headers{"Cookie" => cookie}
    headers["Content-Type"] = "application/json" if json
    headers
  end

  # Minimal in-process CVAT stand-in so the create→estimate path can run without
  # a real CVAT server. Returns one task of `frames` images.
  def with_cvat_stub(frames : Int32, &)
    server = HTTP::Server.new do |ctx|
      ctx.response.content_type = "application/json"
      if ctx.request.path.starts_with?("/api/auth/login")
        ctx.response.print({key: "stub-token"}.to_json)
      else
        ctx.response.print({results: [{size: frames}], next: nil}.to_json)
      end
    end
    addr = server.bind_unused_port("127.0.0.1")
    spawn { server.listen }
    Fiber.yield
    begin
      yield "http://127.0.0.1:#{addr.port}"
    ensure
      server.close
    end
  end
end

describe App::GenerationJobs do
  client = AC::SpecHelper.client

  before_each do
    App::Models::UsageCharge.clear
    App::Models::ModelArtifact.clear
    App::Models::GenerationJob.clear
    App::Models::InstancePricing.clear
    App::Models::DockerImage.clear
    App::Models::DeviceProfile.clear
    App::Models::CvatConnection.clear
  end

  describe "authentication & authorization" do
    it "rejects unauthenticated requests with 401" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      res = client.get("/organizations/#{org.id}/jobs")
      res.status_code.should eq(401)
    end

    it "rejects a user who is not a member of the org with 403" do
      owner = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(owner)
      outsider = JobsControllerSpec.make_user("outsider@example.com")
      cookie = JobsControllerSpec.login(client, outsider)

      res = client.get("/organizations/#{org.id}/jobs", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(403)
    end

    it "rejects confirm by a viewer (insufficient permission) with 403" do
      owner = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(owner)
      viewer = JobsControllerSpec.make_user("viewer@example.com")
      org.add(viewer, App::Permissions::Viewer)

      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::AwaitingPayment)

      cookie = JobsControllerSpec.login(client, viewer)
      res = client.post("/organizations/#{org.id}/jobs/#{job.id}/confirm", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(403)
    end
  end

  describe "GET / (index) and GET /:id (show)" do
    it "lists the org's jobs newest first and shows one" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::AwaitingPayment)
      cookie = JobsControllerSpec.login(client, user)

      index = client.get("/organizations/#{org.id}/jobs", headers: JobsControllerSpec.auth_headers(cookie))
      index.status_code.should eq(200)
      # `id` is mass_assignment:false (not repopulated by from_json), so read the
      # wire JSON directly — this also asserts the API exposes the job id.
      ids = JSON.parse(index.body).as_a.map(&.["id"].as_s)
      ids.should contain(job.id.to_s)

      show = client.get("/organizations/#{org.id}/jobs/#{job.id}", headers: JobsControllerSpec.auth_headers(cookie))
      show.status_code.should eq(200)
      JSON.parse(show.body)["id"].as_s.should eq(job.id.to_s)
    end
  end

  describe "POST / (create)" do
    it "rejects a disabled docker image with 400" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile, enabled: false)
      conn = JobsControllerSpec.make_connection(org)
      cookie = JobsControllerSpec.login(client, user)

      body = {cvat_connection_id: conn.id.to_s, cvat_project_id: 42, docker_image_id: image.id.to_s}.to_json
      res = client.post("/organizations/#{org.id}/jobs", headers: JobsControllerSpec.auth_headers(cookie, json: true), body: body)
      res.status_code.should eq(400)
    end

    it "creates a job and returns an estimate (201, AwaitingPayment)" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      JobsControllerSpec.make_pricing
      cookie = JobsControllerSpec.login(client, user)

      JobsControllerSpec.with_cvat_stub(frames: 100) do |base_url|
        conn = JobsControllerSpec.make_connection(org, base_url: base_url)
        body = {cvat_connection_id: conn.id.to_s, cvat_project_id: 42, docker_image_id: image.id.to_s, instance_type: "g4dn.xlarge"}.to_json
        res = client.post("/organizations/#{org.id}/jobs", headers: JobsControllerSpec.auth_headers(cookie, json: true), body: body)

        res.status_code.should eq(201)
        job = App::Models::GenerationJob.from_json(res.body)
        job.state.awaiting_payment?.should be_true
        job.estimated_storage_gb.should_not be_nil
        job.estimated_cost_cents.should_not be_nil
      end
    end
  end

  describe "POST /:id/confirm and /:id/cancel" do
    it "confirms an awaiting-payment job -> Queued" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::AwaitingPayment)
      cookie = JobsControllerSpec.login(client, user)

      res = client.post("/organizations/#{org.id}/jobs/#{job.id}/confirm", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(200)
      App::Models::GenerationJob.from_json(res.body).state.queued?.should be_true
    end

    it "returns 400 when confirming a job that is not awaiting payment" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::Draft)
      cookie = JobsControllerSpec.login(client, user)

      res = client.post("/organizations/#{org.id}/jobs/#{job.id}/confirm", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(400)
    end

    it "cancels an in-flight job -> Cancelled" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::Queued)
      cookie = JobsControllerSpec.login(client, user)

      res = client.post("/organizations/#{org.id}/jobs/#{job.id}/cancel", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(200)
      App::Models::GenerationJob.from_json(res.body).state.cancelled?.should be_true
    end
  end

  describe "GET /:id/artifact" do
    it "returns 404 when the job has not succeeded" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::Running)
      cookie = JobsControllerSpec.login(client, user)

      res = client.get("/organizations/#{org.id}/jobs/#{job.id}/artifact", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(404)
    end

    it "returns a pre-signed download URL for a succeeded job" do
      user = JobsControllerSpec.make_user("owner@example.com")
      org = JobsControllerSpec.make_org(user)
      profile = JobsControllerSpec.make_profile
      image = JobsControllerSpec.make_image(profile)
      conn = JobsControllerSpec.make_connection(org)
      job = JobsControllerSpec.make_job(org, conn, image, App::Models::GenerationJob::State::Succeeded)

      artifact = App::Models::ModelArtifact.new(
        generation_job_id: job.id,
        storage_provider: App::Models::ModelArtifact::StorageProvider::Fake,
        bucket: "model-foundry-artifacts",
        object_key: "org/#{org.id}/job/#{job.id}/model.rpk",
      )
      artifact.save!

      cookie = JobsControllerSpec.login(client, user)
      res = client.get("/organizations/#{org.id}/jobs/#{job.id}/artifact", headers: JobsControllerSpec.auth_headers(cookie))
      res.status_code.should eq(200)

      payload = JSON.parse(res.body)
      payload["object_key"].as_s.should eq(artifact.object_key)
      payload["download_url"].as_s.should contain("op=get")
    end
  end
end
