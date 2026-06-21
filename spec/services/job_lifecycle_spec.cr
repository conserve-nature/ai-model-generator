require "../spec_helper"

# End-to-end coverage of the generation-job lifecycle driven by JobService /
# the reconciler, using the in-process fake storage provider and a controllable
# stub compute provider (so transitions are deterministic without wall-clock
# waits — the real FakeProvider's timing is covered by its own unit spec).
module JobLifecycleSpec
  alias Job = App::Models::GenerationJob
  alias JobState = App::Models::GenerationJob::State

  # A compute double whose poll result is set by the test.
  class StubCompute < App::Services::ComputeProvider
    property next_status : App::Services::ComputeStatus
    getter launched : Array(App::Services::JobSpec) = [] of App::Services::JobSpec
    getter cancelled : Array(String) = [] of String

    def initialize
      @next_status = App::Services::ComputeStatus.new(App::Services::ComputeState::Pending)
    end

    def provider_key : String
      "stub"
    end

    def launch(spec : App::Services::JobSpec) : String
      @launched << spec
      "stub-#{spec.job_id}"
    end

    def poll(ref : String) : App::Services::ComputeStatus
      @next_status
    end

    def cancel(ref : String) : Bool
      @cancelled << ref
      true
    end

    def logs(ref : String) : String?
      "[stub] #{ref}"
    end
  end

  def self.setup_catalogue : NamedTuple(org: App::Models::Organization, conn: App::Models::CvatConnection, image: App::Models::DockerImage)
    org = create_organization

    profile = App::Models::DeviceProfile.new
    profile.key = "imx500"
    profile.name = "Sony IMX500"
    profile.output_format = "rpk"
    profile.default_instance_type = "g4dn.xlarge"
    profile.published = true
    profile.save!

    image = App::Models::DockerImage.new
    image.organization_id = nil # global image
    image.device_profile_id = profile.id
    image.name = "cvat-to-imx500"
    image.image_ref = "registry.example.com/cvat-to-imx500:latest"
    image.default_instance_type = "g4dn.xlarge"
    image.enabled = true
    image.save!

    conn = App::Models::CvatConnection.new
    conn.organization_id = org.id
    conn.name = "Primary CVAT"
    conn.base_url = "https://cvat.example.com"
    conn.username = "robot"
    conn.auth_kind = App::Models::CvatConnection::AuthKind::Token
    conn.credential = "secret-cvat-token"
    conn.save!

    pricing = App::Models::InstancePricing.new
    pricing.compute_provider = "fake" # == App::COMPUTE_PROVIDER in the test env
    pricing.region = App::AWS_REGION
    pricing.instance_type = "g4dn.xlarge"
    pricing.price_cents_per_hour = 100_i64
    pricing.margin_multiplier = 1.4
    pricing.save!

    {org: org, conn: conn, image: image}
  end

  # Build a job already past estimation (the CVAT-dependent step), in the state
  # the user reaches after the upfront estimate.
  def self.awaiting_payment_job(org, conn, image, storage_gb = 1) : Job
    job = Job.new(
      organization_id: org.id,
      created_by: org.owner_id,
      cvat_connection_id: conn.id,
      cvat_project_id: 42_i64,
      docker_image_id: image.id,
      instance_type: "g4dn.xlarge",
      compute_provider: App::COMPUTE_PROVIDER,
      state: JobState::AwaitingPayment,
    )
    job.estimated_storage_gb = storage_gb
    job.estimated_cost_cents = 140_i64
    job.save!
    job
  end
end

describe "GenerationJob lifecycle" do
  stub = JobLifecycleSpec::StubCompute.new

  before_each do
    App::Models::UsageCharge.clear
    App::Models::ModelArtifact.clear
    App::Models::GenerationJob.clear
    App::Models::InstancePricing.clear
    App::Models::DockerImage.clear
    App::Models::DeviceProfile.clear
    App::Models::CvatConnection.clear

    stub = JobLifecycleSpec::StubCompute.new
    App::Services::Compute.provider = stub
  end

  after_each do
    # Restore the configured (fake) provider for any other specs.
    App::Services::Compute.provider = App::Services::ComputeProviders::FakeProvider.new
  end

  describe "confirm" do
    it "authorizes a hold and queues the job" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])

      App::Services::JobService.confirm(job)

      job.state.queued?.should be_true
      job.payment_intent_ref.should eq("AUTH-#{job.id}")
    end

    it "refuses to confirm a job that is not awaiting payment" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      job.state = JobLifecycleSpec::JobState::Draft
      job.save!

      expect_raises(App::Services::JobService::JobError, /not awaiting payment/) do
        App::Services::JobService.confirm(job)
      end
    end
  end

  describe "reconcile" do
    it "launches a queued job onto the compute provider with the image arg contract" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      App::Services::JobService.confirm(job)

      App::Services::JobService.reconcile(job)

      job.state.provisioning?.should be_true
      job.provider_ref.should eq("stub-#{job.id}")

      stub.launched.size.should eq(1)
      spec = stub.launched.first
      spec.image_ref.should eq("registry.example.com/cvat-to-imx500:latest")
      spec.instance_type.should eq("g4dn.xlarge")
      spec.env["CVAT_BASE_URL"].should eq("https://cvat.example.com")
      spec.env["CVAT_TOKEN"].should eq("secret-cvat-token") # token-auth: returned verbatim
      spec.env["CVAT_PROJECT_ID"].should eq("42")
      spec.env["OUTPUT_FORMAT"].should eq("rpk")
      spec.env["OUTPUT_UPLOAD_URL"].should contain("op=put")
    end

    it "records the provider start time when the job begins running" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      App::Services::JobService.confirm(job)
      App::Services::JobService.reconcile(job) # -> Provisioning

      started = Time.utc(2026, 6, 20, 10, 0, 0)
      stub.next_status = App::Services::ComputeStatus.new(
        App::Services::ComputeState::Running, started)
      App::Services::JobService.reconcile(job)

      job.state.running?.should be_true
      job.started_at.should eq(started)
    end

    it "completes a succeeded job: bills runtime and registers the artifact" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      App::Services::JobService.confirm(job)
      App::Services::JobService.reconcile(job) # -> Provisioning

      started = Time.utc(2026, 6, 20, 10, 0, 0)
      stopped = started + 1.hour
      stub.next_status = App::Services::ComputeStatus.new(
        App::Services::ComputeState::Succeeded, started, stopped)
      App::Services::JobService.reconcile(job)

      job.state.succeeded?.should be_true
      job.runtime_seconds.should eq(3600)

      charge = App::Models::UsageCharge.find_by?(generation_job_id: job.id)
      charge.should_not be_nil
      charge = charge.not_nil!
      charge.unit_rate_cents.should eq(140_i64) # ceil(100 * 1.4)
      charge.amount_cents.should eq(140_i64)    # 140 * 3600/3600
      charge.runtime_seconds.should eq(3600)
      charge.stripe_usage_record_id.should eq("AUTH-#{job.id}") # captured against the hold

      artifact = App::Models::ModelArtifact.find_by?(generation_job_id: job.id)
      artifact.should_not be_nil
      artifact = artifact.not_nil!
      artifact.storage_provider.fake?.should be_true
      artifact.object_key.should eq("org/#{job.organization_id}/job/#{job.id}/model.rpk")
    end

    it "fails a job when the compute provider reports failure and releases the hold" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      App::Services::JobService.confirm(job)
      App::Services::JobService.reconcile(job) # -> Provisioning

      stub.next_status = App::Services::ComputeStatus.new(
        App::Services::ComputeState::Failed, error: "container crashed")
      App::Services::JobService.reconcile(job)

      job.state.failed?.should be_true
      job.error_message.should eq("container crashed")
      App::Models::UsageCharge.find_by?(generation_job_id: job.id).should be_nil
    end
  end

  describe "cancel" do
    it "cancels an in-flight job and signals the compute provider" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      App::Services::JobService.confirm(job)
      App::Services::JobService.reconcile(job) # -> Provisioning, provider_ref set

      App::Services::JobService.cancel(job)

      job.state.cancelled?.should be_true
      job.finished_at.should_not be_nil
      stub.cancelled.should contain("stub-#{job.id}")
    end

    it "refuses to cancel a terminal job" do
      cat = JobLifecycleSpec.setup_catalogue
      job = JobLifecycleSpec.awaiting_payment_job(cat[:org], cat[:conn], cat[:image])
      job.state = JobLifecycleSpec::JobState::Succeeded
      job.save!

      expect_raises(App::Services::JobService::JobError, /already finished/) do
        App::Services::JobService.cancel(job)
      end
    end
  end
end
