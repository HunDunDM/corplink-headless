# Each result is one action and one image reference, separated by a space.
def identifier:
    if type != "string" or . == "" or startswith("-") or test("[[:space:][:cntrl:]]")
    then error("Invalid Apple image reference or digest") else . end;

if length != 1 or (.[0] | type) != "array"
then error("Expected one Apple image inventory") else . end
| ($referenced | split("\n") | INDEX(.)) as $used
| .[0][]
| (.configuration.name | identifier) as $name
| if (.variants | type) != "array" then error("Missing Apple image variants") else . end
# Deleting a reference removes all variants, including those for other platforms.
| select((.variants | length) > 0 and all(.variants[]; .config.config.Labels[$key] == "true"))
| ([.configuration.descriptor.digest, .variants[].digest] | map(identifier)) as $digests
| if any($digests[]; $used[.]) then "keep \($name)" else "delete \($name)" end
