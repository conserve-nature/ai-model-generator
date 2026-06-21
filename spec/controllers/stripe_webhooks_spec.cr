require "../spec_helper"
require "openssl/hmac"

# Controller-level coverage for App::StripeWebhooks (/webhooks/stripe).
# The test environment sets STRIPE_WEBHOOK_SECRET (see docker-compose.yml), so the
# controller enforces signature verification — exactly the path worth testing.
module StripeWebhookSpec
  extend self

  # Build a valid Stripe-Signature header: "t=<ts>,v1=<hmac_sha256(secret, ts.payload)>".
  def signature_for(payload : String, timestamp : String = "1700000000") : String
    secret = App::STRIPE_WEBHOOK_SECRET
    signed = "#{timestamp}.#{payload}"
    v1 = OpenSSL::HMAC.hexdigest(OpenSSL::Algorithm::SHA256, secret, signed)
    "t=#{timestamp},v1=#{v1}"
  end
end

describe App::StripeWebhooks do
  client = AC::SpecHelper.client
  payload = {type: "payment_intent.succeeded", id: "evt_123"}.to_json

  it "guards against a misconfigured test env (secret must be set)" do
    # The signature tests below are only meaningful when verification is active.
    App::STRIPE_WEBHOOK_SECRET.empty?.should be_false
  end

  it "accepts a correctly signed webhook" do
    sig = StripeWebhookSpec.signature_for(payload)
    res = client.post("/webhooks/stripe",
      headers: HTTP::Headers{"Content-Type" => "application/json", "Stripe-Signature" => sig},
      body: payload)

    res.status_code.should eq(200)
    JSON.parse(res.body)["received"].as_bool.should be_true
  end

  it "rejects a tampered payload with 401" do
    sig = StripeWebhookSpec.signature_for(payload)
    res = client.post("/webhooks/stripe",
      headers: HTTP::Headers{"Content-Type" => "application/json", "Stripe-Signature" => sig},
      body: payload + " ") # body no longer matches the signature

    res.status_code.should eq(401)
  end

  it "rejects an invalid signature value with 401" do
    res = client.post("/webhooks/stripe",
      headers: HTTP::Headers{"Content-Type" => "application/json", "Stripe-Signature" => "t=1700000000,v1=deadbeef"},
      body: payload)

    res.status_code.should eq(401)
  end

  it "rejects a missing signature header with 401" do
    res = client.post("/webhooks/stripe",
      headers: HTTP::Headers{"Content-Type" => "application/json"},
      body: payload)

    res.status_code.should eq(401)
  end

  it "accepts an unknown event type as long as the signature is valid" do
    other = {type: "customer.created", id: "evt_456"}.to_json
    sig = StripeWebhookSpec.signature_for(other)
    res = client.post("/webhooks/stripe",
      headers: HTTP::Headers{"Content-Type" => "application/json", "Stripe-Signature" => sig},
      body: other)

    res.status_code.should eq(200)
  end
end
