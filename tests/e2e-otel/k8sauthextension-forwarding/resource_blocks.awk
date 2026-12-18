# Reads the output of the debug exporter of the backend collector and prints one line for every
# ResourceSpans block, with tabs between the fields:
#   1  the number of the request to the backend that the block came in
#   2  service.name
#   3  backend.receiver
#   4  backend.tenant_header
#   5  backend.subject
#   6  backend.token_sha256
#   7  sender.subject
#   8  sender.namespace
# A resource attribute that the block does not have is printed as "-", and one with an empty
# value as "(empty)", so that no field is empty.
#
# The debug exporter numbers the blocks of one request from 0, so the block 0 starts a request.

function field(name) {
  if (!(name in attributes)) {
    return "-"
  }
  return attributes[name] == "" ? "(empty)" : attributes[name]
}

function emit() {
  if (!in_block) {
    return
  }
  printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", request, field("service.name"), field("backend.receiver"),
    field("backend.tenant_header"), field("backend.subject"), field("backend.token_sha256"),
    field("sender.subject"), field("sender.namespace")
}

/ResourceSpans #[0-9]+$/ {
  emit()
  split("", attributes)
  in_block = 1
  in_resource = 0
  if ($0 ~ /ResourceSpans #0$/) {
    request++
  }
  next
}

/^Resource attributes:/ {
  in_resource = 1
  next
}

/^ScopeSpans #/ {
  in_resource = 0
}

in_block && in_resource && /^ +-> / {
  line = $0
  sub(/^ +-> /, "", line)
  separator = index(line, ": ")
  if (separator == 0) {
    next
  }
  name = substr(line, 1, separator - 1)
  value = substr(line, separator + 2)
  if (value ~ /^Str\(.*\)$/) {
    value = substr(value, 5, length(value) - 5)
  }
  attributes[name] = value
}

END {
  emit()
}
