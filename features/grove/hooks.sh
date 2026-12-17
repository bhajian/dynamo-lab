# Hooks for the grove feature: messages and read-only views only; everything deployed is in 10-dgd.yaml.
# Grove's own resources (podcliquesets/podcliques/podcliquescalinggroups.grove.io, podgangs.scheduler.grove.io)
# and KAI's PodGroups (podgroups.scheduling.run.ai) are named in full: "pg" is a short name of both.

grove_objects() {
  kubectl get podcliquesets.grove.io,podcliquescalinggroups.grove.io,podcliques.grove.io -n "$DYNAMO_NAMESPACE" 2>/dev/null || true
  kubectl get podgangs.scheduler.grove.io,podgroups.scheduling.run.ai -n "$DYNAMO_NAMESPACE" 2>/dev/null || true
}

post_up() {
  grove_objects
  warn "Grove is installed: every NEW DGD (any feature, serve.sh) now runs as a Grove PodCliqueSet placed by KAI."
  warn "Opt one DGD out with metadata.annotations  nvidia.com/enable-grove: \"false\"; turn Grove off: ./lab.sh platform disable grove"
}

post_down() {
  local left
  # Our own PodCliqueSet can still be listed for a moment (garbage collection after the DGD delete): skip it.
  left="$(kubectl get podcliquesets.grove.io -n "$DYNAMO_NAMESPACE" -o name 2>/dev/null \
    | grep -vx "podcliqueset.grove.io/$FEATURE_DGD" || true)"
  log "Grove stays installed, so new DGDs keep becoming PodCliqueSets. To turn it off:  ./lab.sh platform disable grove"
  if [[ -n "$left" ]]; then
    warn "Other DGDs still run on Grove ($(echo "$left" | tr '\n' ' ')). Remove them (./lab.sh down <feature>)"
    warn "before disabling Grove: their provider stays 'grove' and the Grove operator must be there to clean them up."
  fi
}

status_hook() { grove_objects; kubectl get queues.scheduling.run.ai 2>/dev/null || true; }
