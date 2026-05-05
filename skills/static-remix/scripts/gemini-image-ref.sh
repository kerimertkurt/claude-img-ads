#!/usr/bin/env bash
# gemini-image-ref.sh
# Usage: gemini-image-ref.sh <prompt> <aspect_ratio> <output_path> [reference_image_path]
# Requires: $GEMINI_API_KEY, curl, perl (MIME::Base64 is in Perl core)

set -euo pipefail

if [ $# -lt 3 ]; then
  echo "Usage: $0 <prompt> <aspect_ratio> <output_path> [reference_image_path]" >&2
  exit 1
fi

PROMPT="$1"
ASPECT="$2"
OUTPUT="$3"
REF_IMAGE="${4:-}"

if [ -z "${GEMINI_API_KEY:-}" ]; then
  echo "ERROR: GEMINI_API_KEY environment variable is not set." >&2
  exit 1
fi

API_URL="https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image-preview:generateContent?key=${GEMINI_API_KEY}"

# Build JSON payload using Perl — safe cross-platform JSON encoding + base64.
# MIME::Base64 is in Perl core (no install needed).
PAYLOAD=$(perl -e '
use strict;
use warnings;
use MIME::Base64;

my ($prompt, $aspect, $ref_image) = @ARGV;

sub je {
    my $s = shift;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\r/\\r/g;
    $s =~ s/\t/\\t/g;
    return $s;
}

my $text_part = "{\"text\":\"" . je($prompt) . "\"}";

my $ref_part = "";
if ($ref_image && -f $ref_image) {
    my $mime = "image/jpeg";
    if    ($ref_image =~ /\.png$/i)  { $mime = "image/png";  }
    elsif ($ref_image =~ /\.webp$/i) { $mime = "image/webp"; }
    elsif ($ref_image =~ /\.gif$/i)  { $mime = "image/gif";  }

    open(my $fh, "<:raw", $ref_image) or die "Cannot open $ref_image: $!";
    local $/;
    my $raw = <$fh>;
    close($fh);
    my $b64 = encode_base64($raw, "");  # no line breaks

    $ref_part = ",{\"inline_data\":{\"mime_type\":\"" . je($mime) . "\",\"data\":\"" . $b64 . "\"}}";
}

print "{";
print "\"contents\":[{\"parts\":[" . $text_part . $ref_part . "]}],";
print "\"generationConfig\":{";
print "\"responseModalities\":[\"IMAGE\"],";
print "\"imageConfig\":{\"aspectRatio\":\"" . je($aspect) . "\"}";
print "}";
print "}";
' -- "$PROMPT" "$ASPECT" "$REF_IMAGE")

RESPONSE_FILE="$(mktemp /tmp/gemini-resp-XXXXXX.json)"
trap 'rm -f "$RESPONSE_FILE"' EXIT

HTTP_CODE=$(curl -s -w "%{http_code}" \
  -X POST "$API_URL" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" \
  -o "$RESPONSE_FILE")

if [ "$HTTP_CODE" = "500" ]; then
  echo "HTTP 500 — Gemini server error. Will retry later." >&2
  cat "$RESPONSE_FILE" >&2
  exit 500
fi

if [ "$HTTP_CODE" != "200" ]; then
  echo "HTTP $HTTP_CODE from Gemini API" >&2
  cat "$RESPONSE_FILE" >&2
  exit 1
fi

# Extract and save the image using Perl
perl -e '
use strict;
use warnings;
use MIME::Base64;

my ($output, $resp_file) = @ARGV;

open(my $fh, "<", $resp_file) or die "Cannot open response file: $!";
local $/;
my $json = <$fh>;
close($fh);

# Gemini image response contains inlineData.data with base64 image
if ($json =~ /"data"\s*:\s*"([A-Za-z0-9+\/=\s]+)"/) {
    my $b64 = $1;
    $b64 =~ s/\s+//g;
    my $img = decode_base64($b64);
    open(my $out, ">:raw", $output) or die "Cannot write $output: $!";
    print $out $img;
    close($out);
    print "Saved: $output\n";
} else {
    print STDERR "No image data in response. First 500 chars:\n";
    print STDERR substr($json, 0, 500) . "\n";
    exit 1;
}
' "$OUTPUT" "$RESPONSE_FILE"
