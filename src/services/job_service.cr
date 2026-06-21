require "./cvat_service"
require "./compute"
require "./storage"
require "./usage_billing"
require "../models/generation_job"
require "../models/model_artifact"
require "../models/docker_image"
require "../models/device_profile"
require "../models/cvat_connection"

module App::Services
  # Orchestrates the generation-job lifecycle: estimate, confirm (authorize hold),
  # launch on the compute provider, poll to completion, register the artifact and
  # bill actual runtime. Driven by the JobReconciler cron.
  module JobService
    Log = ::Log.for(self)

    # Heuristic runtime for the upfront estimate (refined later from history).
    PROVISION_SECONDS = 60
    SECONDS_PER_IMAGE = (ENV["ESTIMATE_SECONDS_PER_IMAGE"]? || "1.5").to_f
    ARTIFACT_TTL      = App::ARTIFACT_URL_TTL_SECONDS.seconds

    class JobError < Exception; end

    struct CreateParams
      getter cvat_connection_id : UUID
      getter cvat_project_id : Int64
      getter docker_image_id : UUID
      getter instance_type : String?

      def initialize(@cvat_connection_id, @cvat_project_id, @docker_image_id, @instance_type = nil)
      end
    end

    # Create a Draft job, inspect CVAT, and produce an estimate -> AwaitingPayment.
    def self.create_and_estimate(org : App::Models::Organization, user_id : UUID, params : CreateParams) : App::Models::GenerationJob
      conn = App::Models::CvatConnection.find_by(id: params.cvat_connection_id, organization_id: org.id)

      image = App::Models::DockerImage.find!(params.docker_image_id)
      unless image.global? || image.organization_id == org.id
        raise JobError.new("Docker image not available to this organization")
      end
      raise JobError.new("Docker image is disabled") unless image.enabled

      profile = image.device_profile.not_nil!
      instance_type = params.instance_type || image.default_instance_type || profile.default_instance_type
      raise JobError.new("No instance type specified and no default configured") unless instance_type

      job = App::Models::GenerationJob.new(
        organization_id: org.id,
        created_by: user_id,
        cvat_connection_id: conn.id,
        cvat_project_id: params.cvat_project_id,
        docker_image_id: image.id,
        instance_type: instance_type,
        compute_provider: App::COMPUTE_PROVIDER,
        state: App::Models::GenerationJob::State::Estimating
      )
      job.save!

      begin
        estimate = CvatService.estimate(conn, params.cvat_project_id)
        expected_seconds = (PROVISION_SECONDS + estimate.image_count * SECONDS_PER_IMAGE).to_i
        job.estimated_storage_gb = estimate.estimated_storage_gb
        job.estimated_cost_cents = UsageBilling.amount_for(instance_type, expected_seconds)
        job.state = App::Models::GenerationJob::State::AwaitingPayment
        job.save!
      rescue ex
        job.state = App::Models::GenerationJob::State::Failed
        job.error_message = "Estimation failed: #{ex.message}"
        job.save!
        raise JobError.new(job.error_message)
      end

      job
    end

    # Authorize the payment hold and queue the job for launch.
    def self.confirm(job : App::Models::GenerationJob) : App::Models::GenerationJob
      unless job.state.awaiting_payment?
        raise JobError.new("Job is not awaiting payment (state=#{job.state})")
      end

      job.payment_intent_ref = UsageBilling.authorize(job)
      job.state = App::Models::GenerationJob::State::Queued
      job.save!
      job
    end

    # Cancel a job that has not yet completed.
    def self.cancel(job : App::Models::GenerationJob) : App::Models::GenerationJob
      raise JobError.new("Job already finished") if job.terminal?

      if ref = job.provider_ref
        Compute.provider.cancel(ref)
      end
      UsageBilling.release(job)

      job.state = App::Models::GenerationJob::State::Cancelled
      job.finished_at = Time.utc
      job.save!
      job
    end

    # ----- Reconciliation (called by the cron job) ------------------------------

    def self.reconcile_all
      jobs = App::Models::GenerationJob
        .where("state IN ('Queued', 'Provisioning', 'Running', 'Uploading')")
        .to_a
      jobs.each do |job|
        begin
          reconcile(job)
        rescue ex
          Log.error(exception: ex) { "Reconcile failed for job #{job.id}" }
        end
      end
    end

    def self.reconcile(job : App::Models::GenerationJob)
      if job.state.queued?
        launch(job)
        return
      end

      ref = job.provider_ref
      return unless ref
      status = Compute.provider.poll(ref)

      case status.state
      when .provisioning?
        transition(job, App::Models::GenerationJob::State::Provisioning, status)
      when .running?
        transition(job, App::Models::GenerationJob::State::Running, status)
      when .succeeded?
        complete(job, status)
      when .failed?
        fail_job(job, status.error || "compute job failed", status)
      else
        # Pending: nothing to do yet
      end
    end

    # ----- Internals ------------------------------------------------------------

    private def self.launch(job : App::Models::GenerationJob)
      conn = job.cvat_connection.not_nil!
      image = job.docker_image.not_nil!
      profile = image.device_profile.not_nil!

      key = Storage.provider.artifact_key(job.organization_id, job.id, profile.output_format)
      upload_url = Storage.provider.presigned_put(key, ARTIFACT_TTL)

      env = {
        "CVAT_BASE_URL"     => conn.base_url,
        "CVAT_TOKEN"        => CvatService.mint_token(conn),
        "CVAT_PROJECT_ID"   => job.cvat_project_id.to_s,
        "OUTPUT_UPLOAD_URL" => upload_url,
        "OUTPUT_FORMAT"     => profile.output_format,
        "WORK_DIR"          => "/work",
        "JOB_ID"            => job.id.to_s,
      }

      reg_user = nil
      reg_pass = nil
      if rc_id = image.registry_credential_id
        if rc = App::Models::RegistryCredential.find?(rc_id)
          reg_user = rc.username
          reg_pass = rc.credential
        end
      end

      spec = JobSpec.new(
        job_id: job.id,
        org_id: job.organization_id,
        image_ref: image.image_ref,
        instance_type: job.instance_type,
        storage_gb: job.estimated_storage_gb || 20,
        env: env,
        registry_username: reg_user,
        registry_password: reg_pass
      )

      job.provider_ref = Compute.provider.launch(spec)
      job.state = App::Models::GenerationJob::State::Provisioning
      job.save!
      Log.info { "Launched job #{job.id} ref=#{job.provider_ref}" }
    end

    private def self.transition(job, state, status : ComputeStatus)
      changed = false
      if job.state != state
        job.state = state
        changed = true
      end
      if (started = status.started_at) && job.started_at.nil?
        job.started_at = started
        changed = true
      end
      job.save! if changed
    end

    private def self.complete(job : App::Models::GenerationJob, status : ComputeStatus)
      job.state = App::Models::GenerationJob::State::Uploading

      started = status.started_at || job.started_at || Time.utc
      stopped = status.stopped_at || Time.utc
      runtime = (stopped - started).total_seconds.ceil.to_i
      runtime = 1 if runtime < 1

      job.started_at = started
      job.finished_at = stopped
      job.runtime_seconds = runtime

      register_artifact(job)
      UsageBilling.finalize(job, runtime)

      job.state = App::Models::GenerationJob::State::Succeeded
      job.save!
      Log.info { "Job #{job.id} succeeded (runtime=#{runtime}s)" }
    end

    private def self.register_artifact(job : App::Models::GenerationJob)
      return if App::Models::ModelArtifact.find_by?(generation_job_id: job.id)

      image = job.docker_image.not_nil!
      profile = image.device_profile.not_nil!
      key = Storage.provider.artifact_key(job.organization_id, job.id, profile.output_format)
      meta = Storage.provider.head(key)

      App::Models::ModelArtifact.new(
        generation_job_id: job.id,
        storage_provider: Storage.provider.storage_enum,
        bucket: Storage.provider.bucket,
        object_key: key,
        size_bytes: meta.try(&.size_bytes),
        checksum: meta.try(&.checksum)
      ).save!
    end

    private def self.fail_job(job : App::Models::GenerationJob, message : String, status : ComputeStatus)
      job.state = App::Models::GenerationJob::State::Failed
      job.error_message = message
      job.started_at = status.started_at if status.started_at
      job.finished_at = status.stopped_at || Time.utc
      UsageBilling.release(job)
      job.save!
      Log.warn { "Job #{job.id} failed: #{message}" }
    end

    # Pre-signed download URL for a completed job's artifact.
    def self.download_url(job : App::Models::GenerationJob) : String
      artifact = App::Models::ModelArtifact.find_by?(generation_job_id: job.id)
      raise JobError.new("No artifact available") unless artifact
      Storage.provider.presigned_get(artifact.object_key, ARTIFACT_TTL)
    end
  end
end
