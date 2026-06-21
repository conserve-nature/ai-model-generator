# Unit spec for the SigV4 signer — pure, no database required.
ENV["PG_DATABASE_URL"] ||= "postgres://localhost/unused_by_this_spec"
ENV["JWT_SECRET"] ||= "test-secret"

require "spec"
require "../../../src/services/aws/sigv4"

alias SigV4 = App::Services::AWS::SigV4

# Fixed inputs so signatures are deterministic across runs.
private def signer
  SigV4.new("AKIDEXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "us-east-1")
end

private FIXED_TIME = Time.utc(2015, 8, 30, 12, 36, 0)

describe App::Services::AWS::SigV4 do
  describe ".aws_encode" do
    it "leaves RFC3986 unreserved characters unescaped" do
      SigV4.aws_encode("aZ09-_.~").should eq("aZ09-_.~")
    end

    it "percent-encodes spaces and reserved characters uppercase" do
      SigV4.aws_encode("a b+c").should eq("a%20b%2Bc")
    end

    it "encodes the slash by default" do
      SigV4.aws_encode("a/b").should eq("a%2Fb")
    end

    it "preserves the slash when encode_slash is false" do
      SigV4.aws_encode("a/b", encode_slash: false).should eq("a/b")
    end

    it "encodes multibyte UTF-8 byte-by-byte" do
      # '~' must stay literal; the euro sign is three UTF-8 bytes.
      SigV4.aws_encode("€").should eq("%E2%82%AC")
    end
  end

  describe "#signed_json_headers" do
    it "returns the canonical AWS JSON headers with a 64-hex signature" do
      headers = signer.signed_json_headers(
        "ecs", "ecs.us-east-1.amazonaws.com",
        "AmazonEC2ContainerServiceV20141113.RunTask", %({"cluster":"x"}), FIXED_TIME)

      headers["Content-Type"].should eq("application/x-amz-json-1.1")
      headers["X-Amz-Date"].should eq("20150830T123600Z")
      headers["X-Amz-Target"].should eq("AmazonEC2ContainerServiceV20141113.RunTask")

      auth = headers["Authorization"]
      auth.should start_with("AWS4-HMAC-SHA256 ")
      auth.should contain("Credential=AKIDEXAMPLE/20150830/us-east-1/ecs/aws4_request")
      auth.should contain("SignedHeaders=content-type;host;x-amz-date;x-amz-target")
      signature = auth.split("Signature=").last
      signature.should match(/\A[0-9a-f]{64}\z/)
    end

    it "is deterministic for identical inputs" do
      a = signer.signed_json_headers("ecs", "h", "T", "body", FIXED_TIME)
      b = signer.signed_json_headers("ecs", "h", "T", "body", FIXED_TIME)
      a["Authorization"].should eq(b["Authorization"])
    end

    it "changes the signature when the body changes" do
      a = signer.signed_json_headers("ecs", "h", "T", "body-1", FIXED_TIME)
      b = signer.signed_json_headers("ecs", "h", "T", "body-2", FIXED_TIME)
      a["Authorization"].should_not eq(b["Authorization"])
    end
  end

  describe "#presign_s3" do
    it "builds a virtual-hosted URL with the signing query parameters" do
      url = signer.presign_s3("GET", "my-bucket", "org/1/model.rpk", 900, FIXED_TIME)

      url.should start_with("https://my-bucket.s3.us-east-1.amazonaws.com/org/1/model.rpk?")
      url.should contain("X-Amz-Algorithm=AWS4-HMAC-SHA256")
      url.should contain("X-Amz-Credential=AKIDEXAMPLE%2F20150830%2Fus-east-1%2Fs3%2Faws4_request")
      url.should contain("X-Amz-Date=20150830T123600Z")
      url.should contain("X-Amz-Expires=900")
      url.should contain("X-Amz-SignedHeaders=host")
      url.should match(/X-Amz-Signature=[0-9a-f]{64}\z/)
    end

    it "differs between GET and PUT (method is signed)" do
      get = signer.presign_s3("GET", "b", "k", 900, FIXED_TIME)
      put = signer.presign_s3("PUT", "b", "k", 900, FIXED_TIME)
      get.split("X-Amz-Signature=").last.should_not eq(put.split("X-Amz-Signature=").last)
    end
  end
end
