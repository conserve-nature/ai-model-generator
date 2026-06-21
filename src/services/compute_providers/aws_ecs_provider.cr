require "http/client"
require "json"
require "../compute_provider"
require "../aws/sigv4"

module App::Services::ComputeProviders
  # Runs a generation job as an ECS task on an EC2 GPU capacity provider.
  #
  # Lifecycle: RegisterTaskDefinition (per job, for the image + env) -> RunTask
  # (placed on the GPU capacity provider, which scales the backing ASG from 0)
  # -> DescribeTasks (poll lastStatus + startedAt/stoppedAt for billing).
  #
  # NOTE: requires a configured cluster, GPU capacity provider/ASG, execution
  # role, subnets and security groups. The GPU EC2 AMI and EBS scratch sizing are
  # handled at the ASG/launch-template level (see ARCHITECTURE.md §5.2). This is
  # the integration to validate against a live AWS account.
  class AwsEcsProvider < App::Services::ComputeProvider
    API_VERSION = "AmazonEC2ContainerServiceV20141113"

    TASK_FAMILY = ENV["ECS_TASK_FAMILY"]? || "model-foundry-job"
    TASK_CPU    = ENV["ECS_TASK_CPU"]? || "2048"
    TASK_MEMORY = ENV["ECS_TASK_MEMORY"]? || "8192"

    def initialize
      @signer = App::Services::AWS::SigV4.new(App::AWS_ACCESS_KEY_ID, App::AWS_SECRET_ACCESS_KEY, App::AWS_REGION)
      @host = "ecs.#{App::AWS_REGION}.amazonaws.com"
    end

    def provider_key : String
      "aws"
    end

    def launch(spec : App::Services::JobSpec) : String
      task_def_arn = register_task_definition(spec)
      run_task(spec, task_def_arn)
    end

    def poll(ref : String) : App::Services::ComputeStatus
      body = {cluster: App::ECS_CLUSTER, tasks: [ref]}.to_json
      result = call("DescribeTasks", body)
      tasks = result["tasks"].as_a
      return App::Services::ComputeStatus.new(App::Services::ComputeState::Failed, error: "task not found") if tasks.empty?

      task = tasks.first
      last_status = task["lastStatus"]?.try(&.as_s) || "PENDING"
      started_at = epoch(task["startedAt"]?)
      stopped_at = epoch(task["stoppedAt"]?)

      case last_status
      when "PROVISIONING", "PENDING", "ACTIVATING"
        App::Services::ComputeStatus.new(App::Services::ComputeState::Provisioning, started_at)
      when "RUNNING", "DEACTIVATING", "STOPPING", "DEPROVISIONING"
        App::Services::ComputeStatus.new(App::Services::ComputeState::Running, started_at)
      when "STOPPED"
        exit_code = task["containers"]?.try(&.as_a.first?).try(&.["exitCode"]?).try(&.as_i?)
        if exit_code == 0
          App::Services::ComputeStatus.new(App::Services::ComputeState::Succeeded, started_at, stopped_at)
        else
          reason = task["stoppedReason"]?.try(&.as_s) || "exit code #{exit_code}"
          App::Services::ComputeStatus.new(App::Services::ComputeState::Failed, started_at, stopped_at, reason)
        end
      else
        App::Services::ComputeStatus.new(App::Services::ComputeState::Provisioning, started_at)
      end
    end

    def cancel(ref : String) : Bool
      body = {cluster: App::ECS_CLUSTER, task: ref, reason: "cancelled by user"}.to_json
      call("StopTask", body)
      true
    rescue
      false
    end

    def logs(ref : String) : String?
      # Logs are shipped to CloudWatch (awslogs driver). Streaming them is a
      # CloudWatch Logs GetLogEvents call — left as a follow-up.
      "Logs available in CloudWatch group #{App::ECS_LOG_GROUP} for task #{ref}"
    end

    # ----- internals -----------------------------------------------------------

    private def register_task_definition(spec : App::Services::JobSpec) : String
      environment = spec.env.map { |k, v| {name: k, value: v} }

      container = {
        name:                 "generator",
        image:                spec.image_ref,
        essential:            true,
        environment:          environment,
        resourceRequirements: [{type: "GPU", value: "1"}],
        memory:               TASK_MEMORY.to_i,
        logConfiguration:     {
          logDriver: "awslogs",
          options:   {
            "awslogs-group"         => App::ECS_LOG_GROUP,
            "awslogs-region"        => App::AWS_REGION,
            "awslogs-stream-prefix" => spec.job_id.to_s,
          },
        },
      }

      body = {
        family:                  TASK_FAMILY,
        requiresCompatibilities: ["EC2"],
        networkMode:             "awsvpc",
        cpu:                     TASK_CPU,
        memory:                  TASK_MEMORY,
        executionRoleArn:        App::ECS_TASK_EXECUTION_ROLE,
        containerDefinitions:    [container],
      }.to_json

      result = call("RegisterTaskDefinition", body)
      result["taskDefinition"]["taskDefinitionArn"].as_s
    end

    private def run_task(spec : App::Services::JobSpec, task_def_arn : String) : String
      body = {
        cluster:                  App::ECS_CLUSTER,
        taskDefinition:           task_def_arn,
        count:                    1,
        capacityProviderStrategy: [{capacityProvider: App::ECS_GPU_CAPACITY_PROVIDER, weight: 1}],
        networkConfiguration:     {
          awsvpcConfiguration: {
            subnets:        App::ECS_SUBNETS,
            securityGroups: App::ECS_SECURITY_GROUPS,
            assignPublicIp: "DISABLED",
          },
        },
        tags: [
          {key: "org_id", value: spec.org_id.to_s},
          {key: "job_id", value: spec.job_id.to_s},
        ],
      }.to_json

      result = call("RunTask", body)
      failures = result["failures"]?.try(&.as_a)
      if failures && !failures.empty?
        raise "ECS RunTask failed: #{failures.first}"
      end
      result["tasks"].as_a.first["taskArn"].as_s
    end

    private def call(action : String, body : String) : JSON::Any
      target = "#{API_VERSION}.#{action}"
      headers = @signer.signed_json_headers("ecs", @host, target, body)
      response = HTTP::Client.post("https://#{@host}/", headers: headers, body: body)
      unless response.success?
        raise "ECS #{action} error (#{response.status_code}): #{response.body}"
      end
      JSON.parse(response.body)
    end

    private def epoch(value : JSON::Any?) : Time?
      return nil unless value
      if num = value.as_f?
        Time.unix(num.to_i64)
      elsif num = value.as_i64?
        Time.unix(num)
      else
        nil
      end
    end
  end
end
