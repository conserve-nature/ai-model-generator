require "./compute_provider"
require "./compute_providers/fake_provider"
require "./compute_providers/aws_ecs_provider"

module App::Services
  # Resolves the active ComputeProvider from configuration. Swap implementations
  # by setting COMPUTE_PROVIDER (fake | aws).
  module Compute
    @@provider : ComputeProvider?

    def self.provider : ComputeProvider
      @@provider ||= build
    end

    def self.provider=(p : ComputeProvider)
      @@provider = p
    end

    private def self.build : ComputeProvider
      case App::COMPUTE_PROVIDER
      when "aws"
        ComputeProviders::AwsEcsProvider.new
      else
        ComputeProviders::FakeProvider.new
      end
    end
  end
end
