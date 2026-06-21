# Unit spec for CryptoService — pure, no database required.
# Deliberately does NOT require spec_helper (which connects to Postgres); set the
# constants that src/constants.cr reads at load time, then require only the unit.
ENV["PG_DATABASE_URL"] ||= "postgres://localhost/unused_by_this_spec"
ENV["JWT_SECRET"] ||= "test-secret"

require "spec"
require "../../src/services/crypto_service"

alias CryptoService = App::Services::CryptoService

describe App::Services::CryptoService do
  it "round-trips a plaintext string" do
    secret = "cvat-token-abc123"
    CryptoService.decrypt(CryptoService.encrypt(secret)).should eq(secret)
  end

  it "round-trips empty and unicode strings" do
    ["", "héllo 🌍", "a" * 5000].each do |secret|
      CryptoService.decrypt(CryptoService.encrypt(secret)).should eq(secret)
    end
  end

  it "produces a different ciphertext each time (random IV)" do
    a = CryptoService.encrypt("same-input")
    b = CryptoService.encrypt("same-input")
    a.should_not eq(b)
    CryptoService.decrypt(a).should eq("same-input")
    CryptoService.decrypt(b).should eq("same-input")
  end

  it "rejects a tampered ciphertext (HMAC failure)" do
    encoded = CryptoService.encrypt("important")
    raw = Base64.decode(encoded)
    # Flip a bit in the ciphertext body (past iv[16] + mac[32]).
    raw[raw.size - 1] ^= 0x01_u8
    tampered = Base64.strict_encode(raw)

    expect_raises(Exception, /authentication failed/) do
      CryptoService.decrypt(tampered)
    end
  end

  it "rejects a tampered MAC" do
    encoded = CryptoService.encrypt("important")
    raw = Base64.decode(encoded)
    raw[16] ^= 0x01_u8 # first byte of the 32-byte MAC
    tampered = Base64.strict_encode(raw)

    expect_raises(Exception, /authentication failed/) do
      CryptoService.decrypt(tampered)
    end
  end

  it "rejects a too-short ciphertext" do
    expect_raises(Exception, /too short/) do
      CryptoService.decrypt(Base64.strict_encode(Bytes.new(10)))
    end
  end
end
