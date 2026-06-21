require "./storage_provider"
require "./storage_providers/fake_provider"
require "./storage_providers/s3_provider"

module App::Services
  # Resolves the active StorageProvider from configuration. Swap implementations
  # by setting STORAGE_PROVIDER (fake | s3 | azure_blob).
  module Storage
    @@provider : StorageProvider?

    def self.provider : StorageProvider
      @@provider ||= build
    end

    def self.provider=(p : StorageProvider)
      @@provider = p
    end

    private def self.build : StorageProvider
      case App::STORAGE_PROVIDER
      when "s3"
        StorageProviders::S3Provider.new
        # when "azure_blob" then StorageProviders::AzureBlobProvider.new  # future
      else
        StorageProviders::FakeProvider.new
      end
    end
  end
end
