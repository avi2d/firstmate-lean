#!/usr/bin/env bash
# Behavior tests for bin/board-sections/check-sections.py.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "\${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/board-sections/check-sections.py"
TMP_ROOT=$(fm_test_tmproot fm-check-sections)

write_valid_plan_report() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/board.html" <<'EOF'
<!doctype html>
<html><head><meta charset="utf-8"><title>t</title></head>
<body>
<article data-report-type="plan" data-captain-choice="yes">
<section data-section="context" data-form="theses"><h2>Context</h2><ul><li>one</li></ul></section>
<section data-section="proposal" data-form="theses"><h2>Proposal</h2><ul><li>two</li></ul></section>
<section data-section="design" data-form="excalidraw"><h2>Design</h2>
<figure><img src="design.png" alt="boxes and arrows"><a href="design.excalidraw">source</a></figure></section>
<section data-section="steps" data-form="table"><h2>Steps</h2>
<table><thead><tr><th>Step</th><th>Owner</th></tr></thead><tbody><tr><td>a</td><td>b</td></tr></tbody></table></section>
<section data-section="risks" data-form="theses"><h2>Risks</h2><ul><li>r</li></ul></section>
<section data-section="ask" data-form="choice"><h2>Ask</h2>
<form data-lavish-question="q"><label><input type="radio" name="c" value="yes">Yes</label></form></section>
<section data-section="evidence" data-form="evidence"><h2>Evidence</h2>
<details><summary>log</summary><p>proof</p></details></section>
</article>
</body></html>
EOF
  printf 'png' > "$dir/design.png"
  printf '%s' '{"type":"excalidraw","elements":[{"type":"rectangle"}]}' > "$dir/design.excalidraw"
}

write_image_only_plan_report() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/board.html" <<'EOF'
<!doctype html>
<html><head><meta charset="utf-8"><title>t</title></head>
<body>
<article data-report-type="plan">
<section data-section="context" data-form="theses"><h2>Context</h2><ul><li>one</li></ul></section>
<section data-section="proposal" data-form="theses"><h2>Proposal</h2><ul><li>two</li></ul></section>
<section data-section="design" data-form="excalidraw"><h2>Design</h2>
<figure><img src="data:image/png;base64,iVBORw0KGgo=" alt="rendered diagram"><a href="design.excalidraw">source</a></figure></section>
<section data-section="steps" data-form="table"><h2>Steps</h2>
<table><thead><tr><th>Step</th><th>Owner</th></tr></thead><tbody><tr><td>a</td><td>b</td></tr></tbody></table></section>
<section data-section="risks" data-form="theses"><h2>Risks</h2><ul><li>r</li></ul></section>
<section data-section="evidence" data-form="evidence"><h2>Evidence</h2>
<details><summary>log</summary><p>proof</p></details></section>
</article>
</body></html>
EOF
  printf '%s' '{"type":"excalidraw","elements":[{"type":"rectangle"}]}' > "$dir/design.excalidraw"
}

test_mantis_56_image_only_design_section_is_refused() {
  local dir="$TMP_ROOT/image-only"
  local out rc=0
  write_image_only_plan_report "$dir"
  out=$(python3 "$CHECK" "$dir/board.html" 2>&1) || rc=$?
  expect_code 1 "$rc" "an image-only design section must fail the section check"
  assert_contains "$out" "design: expected relative local asset" "the refusal did not name the image-only design section"
  pass "mantis-56: an image-only design section is refused"
}

test_skills_89_valid_plan_report_passes() {
  local dir="$TMP_ROOT/valid-plan"
  local out rc=0
  write_valid_plan_report "$dir"
  out=$(python3 "$CHECK" "$dir/board.html" 2>&1) || rc=$?
  expect_code 0 "$rc" "a valid plan report must pass the section check"
  assert_contains "$out" "plan: 7 sections OK" "a valid plan report did not report all sections"
  pass "skills-89: a valid plan report passes"
}

test_mantis_56_image_only_design_section_is_refused
test_skills_89_valid_plan_report_passes
