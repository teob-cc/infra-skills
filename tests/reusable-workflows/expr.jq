# The part of GitHub's expression language that the workflows use, so that a test takes its values from
# the workflow file and not from a copy: literals, contexts, ! == != && || ( ), format, contains, and
# success() and always() of a run in which nothing failed.
# Anything else is an error, and so is an input that the workflow does not declare; another property
# that is missing is null, as on GitHub.

def expr_tokens:
  [scan("'(?:[^']|'')*'|&&|\\|\\||==|!=|[!(),]|[A-Za-z_][A-Za-z0-9_.-]*|[0-9]+|[^ \\t\\r\\n]")];

def expr_truthy: . != null and . != false and . != "" and . != 0;
def expr_string: if . == null then "" else tostring end;
def expr_number:
  if . == null or . == false or . == "" then 0 elif . == true then 1
  elif type == "string" then (try tonumber catch nan) else . end;
# Strings compare without case; values of two types compare as numbers.
def expr_equal($a; $b):
  if ($a | type) == "string" and ($b | type) == "string" then ($a | ascii_downcase) == ($b | ascii_downcase)
  elif ($a | type) == ($b | type) then $a == $b
  else ($a | expr_number) == ($b | expr_number) end;

def expr_lookup($context):
  . as $name | split(".") as $path
  | if ($context | has($path[0])) | not then error("unknown context: " + $name)
    elif $path[0] == "inputs" and ($context.inputs | has($path[1] // "") | not) then error("undeclared input: " + $name)
    else reduce $path[] as $key ($context; if type == "object" then .[$key] else null end) end;

def expr_call($name; $args):
  if $name == "format" then
    reduce range(1; $args | length) as $i ($args[0]; split("{\($i - 1)}") | join($args[$i] | expr_string))
  elif $name == "contains" then
    $args[1] as $item
    | if ($args[0] | type) == "array" then any($args[0][]; expr_equal(.; $item))
      else ($args[0] | expr_string | ascii_downcase) | contains($item | expr_string | ascii_downcase) end
  elif ($name == "success" or $name == "always") and $args == [] then true
  else error("unknown function: " + $name) end;

# Input: the tokens. Output: the value, and the tokens that are left.
def expr_parse($context):
  def primary:
    .[0] as $t
    | if $t == null then error("the expression ends too early")
      elif $t == "(" then
        (.[1:] | expr_parse($context)) as $in
        | if $in.rest[0] == ")" then {value: $in.value, rest: $in.rest[1:]} else error("missing )") end
      elif $t == "!" then (.[1:] | primary) | .value |= (expr_truthy | not)
      elif $t | startswith("'") then {value: ($t[1:-1] | gsub("''"; "'")), rest: .[1:]}
      elif $t | test("^[0-9]") then {value: ($t | tonumber), rest: .[1:]}
      elif $t == "true" then {value: true, rest: .[1:]}
      elif $t == "false" then {value: false, rest: .[1:]}
      elif $t == "null" then {value: null, rest: .[1:]}
      elif ($t | test("^[A-Za-z_]") | not) then error("unexpected " + $t)
      elif .[1] == "(" then
        {args: [], rest: .[2:], open: true}
        | until(.open | not;
            if .rest[0] == ")" then .rest |= .[1:] | .open = false
            else
              (.rest | expr_parse($context)) as $arg
              | .args += [$arg.value] | .rest = $arg.rest
              | if .rest[0] == "," then .rest |= .[1:] elif .rest[0] == ")" then . else error("missing )") end
            end)
        | {value: expr_call($t; .args), rest}
      else {value: ($t | expr_lookup($context)), rest: .[1:]} end;
  def comparison:
    primary
    | until(.rest[0] != "==" and .rest[0] != "!=";
        . as $left | (.rest[1:] | primary) as $right
        | {value: (expr_equal($left.value; $right.value) == ($left.rest[0] == "==")), rest: $right.rest});
  def conjunction:
    comparison
    | until(.rest[0] != "&&";
        . as $left | (.rest[1:] | comparison) as $right
        | {value: (if $left.value | expr_truthy then $right.value else $left.value end), rest: $right.rest});
  conjunction
  | until(.rest[0] != "||";
      . as $left | (.rest[1:] | conjunction) as $right
      | {value: (if $left.value | expr_truthy then $left.value else $right.value end), rest: $right.rest});

def expr($context):
  . as $text | (expr_tokens | expr_parse($context))
  | if .rest == [] then .value else error("cannot read the expression: " + $text) end;

# Replaces every ${{ }} of a text by its value.
def fill($context):
  expr_string | gsub("\\$\\{\\{\\s*(?<e>.*?)\\s*\\}\\}"; .e | expr($context) | expr_string);

# The value of an `if:`, which may stand without ${{ }}.
def condition($context):
  gsub("^\\s*\\$\\{\\{|\\}\\}\\s*$"; "") | expr($context) | expr_truthy;

# Input: a job or a step. Whether its `if:` lets it run. `if: false` is a boolean in YAML, not a text.
def runs($context):
  if has("if") then .if | tostring | condition($context) else true end;
