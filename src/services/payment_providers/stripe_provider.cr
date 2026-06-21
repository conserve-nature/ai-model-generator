require "http/client"
require "json"
require "uri"
require "../payment_provider"

module App::Services::PaymentProviders
  # Stripe implementation of the PaymentProvider seam, including the
  # authorize-then-capture flow used for usage-based per-job billing.
  #
  # Holds use PaymentIntents with capture_method=manual. Attaching/confirming a
  # payment method is performed client-side (Stripe Elements); here we create the
  # intent, capture the actual amount on success, and cancel (release) on failure.
  class StripeProvider < App::Services::PaymentProvider
    Log      = ::Log.for(self)
    API_BASE = "https://api.stripe.com/v1"

    def initialize(@secret_key : String = App::STRIPE_SECRET_KEY, @currency : String = "usd")
    end

    def provider_key : String
      "stripe"
    end

    def create_customer(org : App::Models::Organization, email : String) : String
      result = post("/customers", {"name" => org.name, "email" => email})
      id = result["id"].as_s
      org.stripe_customer_id = id
      org.save!
      id
    end

    # Ensure the org has a Stripe customer; create lazily.
    def customer_for(org : App::Models::Organization) : String
      if existing = org.stripe_customer_id
        existing
      else
        email = org.owner.try(&.email) || "billing+#{org.id}@model-foundry.local"
        create_customer(org, email)
      end
    end

    def charge(invoice : App::Models::Invoice, amount : Int64, token : String?) : String
      org = invoice.organization.not_nil!
      params = {
        "amount"         => amount.to_s,
        "currency"       => @currency,
        "customer"       => customer_for(org),
        "confirm"        => "true",
        "capture_method" => "automatic",
        "description"    => "Invoice #{invoice.id}",
      }
      params["payment_method"] = token if token
      post("/payment_intents", params)["id"].as_s
    end

    def refund(payment : App::Models::Payment) : Bool
      return true unless ref = payment.provider_reference
      post("/refunds", {"payment_intent" => ref})
      true
    rescue ex
      Log.error(exception: ex) { "Stripe refund failed for payment #{payment.id}" }
      false
    end

    # ----- usage-based hold flow ----------------------------------------------

    def authorize(org : App::Models::Organization, amount_cents : Int64, idempotency_key : String) : String
      params = {
        "amount"         => (amount_cents < 1 ? 1_i64 : amount_cents).to_s,
        "currency"       => @currency,
        "customer"       => customer_for(org),
        "capture_method" => "manual",
        "description"    => "Model generation hold (#{idempotency_key})",
      }
      post("/payment_intents", params, idempotency_key: idempotency_key)["id"].as_s
    end

    def capture(reference : String, amount_cents : Int64) : String
      amount = amount_cents < 1 ? 1_i64 : amount_cents
      post("/payment_intents/#{reference}/capture", {"amount_to_capture" => amount.to_s})["id"].as_s
    end

    def release(reference : String) : Bool
      post("/payment_intents/#{reference}/cancel", {} of String => String)
      true
    rescue ex
      Log.error(exception: ex) { "Stripe cancel failed for #{reference}" }
      false
    end

    # ----- internals -----------------------------------------------------------

    private def post(path : String, params : Hash(String, String), idempotency_key : String? = nil) : JSON::Any
      body = URI::Params.encode(params)
      headers = HTTP::Headers{
        "Authorization" => "Bearer #{@secret_key}",
        "Content-Type"  => "application/x-www-form-urlencoded",
      }
      headers["Idempotency-Key"] = idempotency_key if idempotency_key

      response = HTTP::Client.post("#{API_BASE}#{path}", headers: headers, body: body)
      unless response.success?
        raise "Stripe error (#{response.status_code}): #{response.body}"
      end
      JSON.parse(response.body)
    end
  end
end
