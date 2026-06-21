require "option_parser"
require "./constants"
require "micrate"
require "pg"

module App
  # Server defaults
  port = DEFAULT_PORT
  host = DEFAULT_HOST
  process_count = DEFAULT_PROCESS_COUNT
  docs = nil
  docs_file = nil

  Micrate::DB.connection_url = PG_DATABASE_URL

  run_job = nil

  # Command line options
  OptionParser.parse(ARGV.dup) do |parser|
    parser.banner = "Usage: #{PROGRAM_NAME} [arguments]"

    parser.on("-b HOST", "--bind=HOST", "Specifies the server host") { |bind_host| host = bind_host }
    parser.on("-p PORT", "--port=PORT", "Specifies the server port") { |bind_port| port = bind_port.to_i }

    parser.on("-w COUNT", "--workers=COUNT", "Specifies the number of processes to handle requests") do |workers|
      process_count = workers.to_i
    end

    parser.on("-r", "--routes", "List the application routes") do
      ActionController::Server.print_routes
      exit 0
    end

    parser.on("-v", "--version", "Display the application version") do
      puts "#{NAME} v#{VERSION}"
      exit 0
    end

    parser.on("--db", "Display the current database migration details") do
      Micrate::Cli.run_status
      exit 0
    end

    parser.on("--rollback", "Roll the database back one version") do
      print "Performing database rollback... "
      Micrate::Cli.run_down
      puts "Done!\n"
      Micrate::Cli.run_status
      exit 0
    end

    parser.on("--run-job=JOB", "Run a job and exit (invoice_generator, overdue_enforcer, entitlement_rebuilder, job_reconciler)") do |job|
      run_job = job
    end

    parser.on("-c URL", "--curl=URL", "Perform a basic health check by requesting the URL") do |url|
      begin
        response = HTTP::Client.get url
        exit 0 if (200..499).includes? response.status_code
        puts "health check failed, received response code #{response.status_code}"
        exit 1
      rescue error
        error.inspect_with_backtrace(STDOUT)
        exit 2
      end
    end

    parser.on("-d", "--docs", "Outputs OpenAPI documentation for this service") do
      docs = ActionController::OpenAPI.generate_open_api_docs(
        title: NAME,
        version: VERSION,
        description: "App description for OpenAPI docs"
      ).to_yaml

      parser.on("-f FILE", "--file=FILE", "Save the docs to a file") do |file|
        docs_file = file
      end
    end

    parser.on("-h", "--help", "Show this help") do
      puts parser
      exit 0
    end
  end

  if docs
    File.write(docs_file.as(String), docs) if docs_file
    puts docs_file ? "OpenAPI written to: #{docs_file}" : docs
    exit 0
  end

  # Load the routes
  puts "Launching #{NAME} v#{VERSION}"
end

# ensure the database is up to date
Micrate::Cli.run_up

# Requiring config here ensures that the option parser runs before
# attempting to connect to databases etc.
require "./config"

module App
  # Run a single job and exit (for K8s CronJob usage)
  if job = run_job
    case job
    when "invoice_generator"
      puts "Running InvoiceGenerator..."
      Jobs::InvoiceGenerator.run
      puts "Done."
    when "overdue_enforcer"
      puts "Running OverdueEnforcer..."
      Jobs::OverdueEnforcer.run
      puts "Done."
    when "entitlement_rebuilder"
      puts "Running EntitlementRebuilder..."
      Jobs::EntitlementRebuilder.run
      puts "Done."
    when "job_reconciler"
      puts "Running JobReconciler..."
      Jobs::JobReconciler.run
      puts "Done."
    else
      STDERR.puts "Unknown job: #{job}"
      STDERR.puts "Available jobs: invoice_generator, overdue_enforcer, entitlement_rebuilder, job_reconciler"
      exit 1
    end
    exit 0
  end

  server = ActionController::Server.new(port, host)

  # (process_count < 1) == `System.cpu_count` but this is not always accurate
  # Clustering using processes, there is no forking once crystal threads drop
  server.cluster(process_count, "-w", "--workers") if process_count != 1

  Process.on_terminate do
    puts "\n > terminating gracefully"
    server.close
  end

  # Start the server
  server.run do
    puts "Listening on #{server.print_addresses}"
  end

  # Shutdown message
  puts "#{NAME} leaps through the veldt\n"
end
