# static-remix

Turn a PDF of winning competitor static ads into on-brand recreations for your product using Gemini 3 Pro Image Preview.

---

## STEP 1 — Locate PDF and Create Run Folder

If the user did not supply a PDF path as an argument to this skill, use AskUserQuestion to ask:
"Please provide the full path to your competitor ads PDF (e.g. ~/Downloads/winning-statics.pdf)."

Expand `~` to the user's home directory. Verify the file exists with `ls` before continuing.

Create the run folder:

```bash
RUN_DIR="$HOME/.claude/skills/static-remix/runs/$(date +%Y%m%d-%H%M)"
mkdir -p "$RUN_DIR/extracted" "$RUN_DIR/production" "$RUN_DIR/briefs"
echo "Run folder: $RUN_DIR"
```

Copy the PDF into the run folder as `source.pdf`.

---

## STEP 2 — Extract Images and Detect Framework Headings

Run this Python extraction script (write it to `$RUN_DIR/extract.py`, then execute it):

```python
import fitz  # PyMuPDF
import json
import sys
import os
from collections import Counter

pdf_path = sys.argv[1]
out_dir = sys.argv[2]

doc = fitz.open(pdf_path)

# --- Auto-detect heading font ---
# Collect all short text spans (< 60 chars) across all pages and tally by font name.
# The most-common font in short spans is assumed to be the heading font.
font_counter = Counter()
for page in doc:
    blocks = page.get_text("dict")["blocks"]
    for b in blocks:
        if b.get("type") != 0:
            continue
        for line in b.get("lines", []):
            for span in line.get("spans", []):
                text = span["text"].strip()
                if 2 < len(text) < 60:
                    font_counter[span["font"]] += 1

if not font_counter:
    print("ERROR: No text found in PDF", file=sys.stderr)
    sys.exit(1)

heading_font = font_counter.most_common(1)[0][0]
print(f"Detected heading font: {heading_font}")

# --- Extract images, labelled by the nearest preceding heading ---
manifest = []
current_heading = "UNKNOWN"

for page_num, page in enumerate(doc):
    blocks = page.get_text("dict")["blocks"]
    img_list = page.get_images(full=True)

    # Collect headings on this page in vertical order
    headings_on_page = []
    for b in blocks:
        if b.get("type") != 0:
            continue
        for line in b.get("lines", []):
            for span in line.get("spans", []):
                if span["font"] == heading_font:
                    text = span["text"].strip()
                    if text:
                        headings_on_page.append((span["bbox"][1], text))  # (y0, text)

    headings_on_page.sort(key=lambda x: x[0])

    for img_index, img in enumerate(img_list):
        xref = img[0]
        # Find image rect on page
        rects = page.get_image_rects(xref)
        img_y = rects[0].y0 if rects else 0

        # Find the last heading above this image
        label = current_heading
        for y, h_text in headings_on_page:
            if y <= img_y:
                label = h_text
                current_heading = h_text

        # Extract image bytes
        base_image = doc.extract_image(xref)
        img_bytes = base_image["image"]
        ext = base_image["ext"]

        filename = f"p{page_num+1:03d}_img{img_index+1:02d}_{label.replace(' ', '_').replace('/', '-')}.{ext}"
        filepath = os.path.join(out_dir, filename)
        with open(filepath, "wb") as f:
            f.write(img_bytes)

        manifest.append({
            "file": filename,
            "framework": label,
            "page": page_num + 1
        })
        print(f"  Saved: {filename}")

# Write manifest
with open(os.path.join(out_dir, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)

# Write framework summary
frameworks = {}
for entry in manifest:
    fw = entry["framework"]
    frameworks.setdefault(fw, []).append(entry["file"])

print("\nFrameworks detected:")
for fw, files in frameworks.items():
    print(f"  {fw}: {len(files)} image(s)")

with open(os.path.join(out_dir, "frameworks.json"), "w") as f:
    json.dump({fw: len(files) for fw, files in frameworks.items()}, f, indent=2)
```

Execute:
```bash
python3 "$RUN_DIR/extract.py" "$PDF_PATH" "$RUN_DIR/extracted"
```

Read `$RUN_DIR/extracted/frameworks.json` and `$RUN_DIR/extracted/manifest.json`. Keep the framework names and image counts in context — you will need them for Step 3.

---

## STEP 3 — Ask the Four Required Questions (NEVER SKIP ANY)

Use AskUserQuestion four times in sequence. Never silently default any answer.

**Question a — Product URL**
Ask: "What is the URL of your product page? (Required — I'll fetch copy, pricing, and the product photo from here.)"

**Question b — Total images**
Ask: "How many total ad images do you want to generate? (e.g. 10, 50, 100)"

**Question c — Variations per concept**
Ask: "How many variations per concept? (Usually 2 — same framework, one axis changes per variation, e.g. camera angle or overlay wording.)"

**Question d — Per-framework split**
Show the user the frameworks you detected and their image counts from Step 2. Then ask:
"Here are the frameworks I found in your PDF:

<list each framework and how many source examples were extracted>

How many ads do you want from each framework? You can say things like:
- '20 US VS THEM, 10 BOLD CLAIM, 10 Before & After, 10 TESTIMONIAL'
- 'even split across all frameworks'

Your per-framework counts × variations must total [total_images from question b]."

**Validation:** Compute `sum(per_framework_counts) × variations`. If it does not equal total_images, show the exact mismatch (e.g. "You asked for 50 images but your split × 2 variations = 44") and use AskUserQuestion to ask the user to correct it. Repeat until the math balances.

**After validation, compute and confirm cost:**
- concepts = total_images / variations
- estimated_cost = total_images × $0.25
- If estimated_cost > $10: use AskUserQuestion to show the estimate and ask "This run will generate [total_images] images at ~$0.25 each = ~$[estimated_cost]. Proceed?"
- If the user says no, stop.

---

## STEP 4 — Fetch Product Page and Product Photo

### 4a — Fetch the product page

```bash
curl -sL "$PRODUCT_URL" -o "$RUN_DIR/product_page.html"
```

Also try the Shopify JSON endpoint to get structured data including image URLs:
```bash
# Strip trailing slash, append .json
SHOPIFY_JSON="${PRODUCT_URL%/}.json"
curl -sL "$SHOPIFY_JSON" -o "$RUN_DIR/product.json" 2>/dev/null || true
```

Extract the product photo URL:
- If `$RUN_DIR/product.json` is valid JSON (check with `python3 -c "import json,sys; d=json.load(open('$RUN_DIR/product.json')); print(d['product']['images'][0]['src'])"`), use the first image URL.
- Otherwise, grep the HTML for the first `<img` tag with `src` containing the product name or `/products/`.

Download the product photo:
```bash
curl -sL "$PRODUCT_PHOTO_URL" -o "$RUN_DIR/product_photo.jpg"
```

### 4b — View the product photo and write a visual description

Use the Read tool to open `$RUN_DIR/product_photo.jpg`. Write a concrete visual description covering:
- Package shape and material (bottle, box, pouch, tube, etc.)
- Primary color(s) of the container
- Cap or closure color and style
- Label typography style (serif/sans, bold/light, all-caps/mixed)
- Key label text visible (brand name, product name, any claims)
- Capsule/softgel/tablet color if a supplement
- Overall brand palette (2–3 dominant colors with rough hex or descriptive names)

Save this as `$RUN_DIR/product_visual.txt`.

Also extract key copy from the product page (price, main offer, key claims) and save as `$RUN_DIR/product_copy.txt`. Pull pricing verbatim — never invent numbers.

---

## STEP 5 — Teardown Source Examples

For each framework in the user's split, select representative source images from `$RUN_DIR/extracted/manifest.json`. Prefer images with more visual content; skip near-duplicates.

For each selected source image, use the Read tool to view it, then write a teardown in `$RUN_DIR/briefs/teardowns.txt`:

```
=== [FRAMEWORK NAME] — Source: [filename] ===
Framework: [name]
Psychological hook: [why it works — loss aversion / social proof / contrast / authority / etc.]
Visual structure: [layout description — hero image placement, text hierarchy, CTA position]
Keep: [elements worth preserving — structure, hook type, visual contrast approach]
Swap: [what to replace with brand-specific content — product shot, colors, copy, claims]
```

---

## STEP 6 — Write Production Briefs

For each concept (total_images / variations concepts total), write one brief to `$RUN_DIR/briefs/concept_NN.txt`. Use a two-digit zero-padded number (01, 02, …).

Brief format:

```
=== CONCEPT [NN] — [FRAMEWORK] ===
Scene description: [Concrete visual: setting, lighting, hero product placement, supporting props or people if any]
Headline (text overlay): "[exact quoted copy — pull pricing/offers verbatim from product_copy.txt, never invent]"
Sub-headline: "[exact quoted copy or leave blank]"
CTA: "[button or footer text]"
Caption (for ad): "[social caption text]"
Aspect ratio: [1:1 | 9:16 | 4:5 — pick based on framework; story/reel=9:16, feed=1:1 or 4:5]

Variation axis: [ONE thing that changes between var_01 and var_02]
  var_01: [description of axis value for variation 1]
  var_02: [description of axis value for variation 2]

Gemini prompt (var_01):
[Full, concrete image generation prompt. Include: product visual description from product_visual.txt,
exact scene, lighting, text overlays with exact copy, style cues, aspect ratio note.
Start with: "Product reference photo provided. Stay strictly on-brand: [paste product_visual.txt summary]"]

Gemini prompt (var_02):
[Same but with the variation axis changed]
```

After writing all briefs, read `$RUN_DIR/briefs/concept_01.txt` through the last concept to verify prompts are complete before proceeding to generation.

---

## STEP 7 — Generate Images

Ensure the helper script exists at `~/.claude/skills/static-remix/scripts/gemini-image-ref.sh` and is executable. If not, write it from the embedded copy at the bottom of this skill file.

Verify `$GEMINI_API_KEY` is set:
```bash
if [ -z "$GEMINI_API_KEY" ]; then
  echo "ERROR: GEMINI_API_KEY environment variable is not set."
  exit 1
fi
```

If not set, use AskUserQuestion to ask the user to set it and continue.

For each concept NN and each variation MM:
1. Read `$RUN_DIR/briefs/concept_NN.txt` to get the prompt and aspect ratio for var_MM.
2. Run:
```bash
~/.claude/skills/static-remix/scripts/gemini-image-ref.sh \
  "$PROMPT" \
  "$ASPECT_RATIO" \
  "$RUN_DIR/production/concept_NN_var_MM.png" \
  "$RUN_DIR/product_photo.jpg"
```
3. If the script exits non-zero with an HTTP 500, add the call to a retry list. Do not retry immediately.
4. After all primary calls complete, retry the HTTP-500 failures once each.

Run sequentially — do not parallelize image generation calls.

Progress: after each image, print `[NN/total] concept_NN_var_MM.png done`.

---

## STEP 8 — Write Report

Write `$RUN_DIR/report.txt`:

```
STATIC-REMIX RUN REPORT
=======================
Run folder : [RUN_DIR]
PDF        : [PDF_PATH]
Product URL: [PRODUCT_URL]
Generated  : [count] images
Date       : [YYYYMMDD-HHMM]

TOP 3 CONCEPTS TO TEST FIRST
-----------------------------
1. Concept [NN] — [FRAMEWORK]: [one-line reason why this should win based on teardown insight]
2. Concept [NN] — [FRAMEWORK]: [one-line reason]
3. Concept [NN] — [FRAMEWORK]: [one-line reason]

TESTING PLAYBOOK
----------------
Budget per creative : $[suggest: ~$20–50/creative to reach significance]
Run duration        : 3–5 days per cohort
Kill criteria       : CTR < 1.5% at 1,000 impressions OR CPC > 2× account average
Winner criteria     : CTR ≥ 2.5% AND ROAS ≥ [pull target from product page if available, else suggest 2×]
Rotation            : Start with top 3; promote survivors, pause bottom 50% at day 3

ALL CONCEPTS
------------
[For each concept:]
Concept [NN] — [FRAMEWORK]
  Headline : [exact copy]
  Caption  : [exact copy]
  var_01   : [variation axis value 1] → concept_NN_var_01.png
  var_02   : [variation axis value 2] → concept_NN_var_02.png
```

---

## STEP 9 — End-of-Run Summary

Post a short chat message (do not dump the full report):

```
Run complete.

Folder  : [RUN_DIR]
Images  : [N] generated ([concepts] concepts × [variations] variations)
Failed  : [N] (see retry list below if any)

Top 3 to test first:
1. Concept [NN] ([FRAMEWORK]) — [one-line reason]
2. Concept [NN] ([FRAMEWORK]) — [one-line reason]
3. Concept [NN] ([FRAMEWORK]) — [one-line reason]

Full report: [RUN_DIR]/report.txt
```

---

## EMBEDDED HELPER SCRIPT

If `~/.claude/skills/static-remix/scripts/gemini-image-ref.sh` does not exist, write this file verbatim and `chmod +x` it:

```bash
#!/usr/bin/env bash
# gemini-image-ref.sh
# Usage: gemini-image-ref.sh <prompt> <aspect_ratio> <output_path> [reference_image_path]
# Requires: $GEMINI_API_KEY, curl, perl

set -euo pipefail

PROMPT="$1"
ASPECT="$2"
OUTPUT="$3"
REF_IMAGE="${4:-}"

API_URL="https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-image-preview:generateContent?key=${GEMINI_API_KEY}"

# Build JSON payload using Perl (safe cross-platform JSON encoding + base64)
PAYLOAD=$(perl -e '
use strict;
use warnings;
use MIME::Base64;

my ($prompt, $aspect, $ref_image) = @ARGV;

# JSON-escape a string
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
    # Detect mime type from extension
    my $mime = "image/jpeg";
    if ($ref_image =~ /\.png$/i) { $mime = "image/png"; }
    elsif ($ref_image =~ /\.webp$/i) { $mime = "image/webp"; }

    open(my $fh, "<:raw", $ref_image) or die "Cannot open $ref_image: $!";
    local $/;
    my $raw = <$fh>;
    close($fh);
    my $b64 = encode_base64($raw, "");  # no newlines in output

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

# Call the API
RESPONSE_FILE="$(mktemp)"
HTTP_CODE=$(curl -s -w "%{http_code}" \
  -X POST "$API_URL" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" \
  -o "$RESPONSE_FILE")

if [ "$HTTP_CODE" = "500" ]; then
  echo "HTTP 500 from Gemini API" >&2
  cat "$RESPONSE_FILE" >&2
  rm -f "$RESPONSE_FILE"
  exit 500
fi

if [ "$HTTP_CODE" != "200" ]; then
  echo "HTTP $HTTP_CODE from Gemini API" >&2
  cat "$RESPONSE_FILE" >&2
  rm -f "$RESPONSE_FILE"
  exit 1
fi

# Extract base64 image from response using Perl
perl -e '
use strict;
use warnings;
use MIME::Base64;

my $output = $ARGV[0];
local $/;
open(my $fh, "<", $ARGV[1]) or die "Cannot open response: $!";
my $json = <$fh>;
close($fh);

# Extract the first base64 data blob from the JSON response
# Gemini returns: "inlineData":{"mimeType":"image/png","data":"BASE64..."}
if ($json =~ /"data"\s*:\s*"([A-Za-z0-9+\/=\n]+)"/) {
    my $b64 = $1;
    $b64 =~ s/\s+//g;
    my $img = decode_base64($b64);
    open(my $out, ">:raw", $output) or die "Cannot write $output: $!";
    print $out $img;
    close($out);
    print "Saved: $output\n";
} else {
    print STDERR "No image data found in response\n";
    print STDERR substr($json, 0, 500) . "\n";
    exit 1;
}
' "$OUTPUT" "$RESPONSE_FILE"

EXIT_CODE=$?
rm -f "$RESPONSE_FILE"
exit $EXIT_CODE
```
