{ lib, allowCooldown ? false }:
let
  strings = [ "args" "bump" "verify" "exempt" ];
  knownKeys = strings ++ lib.optional allowCooldown "cooldown";
  nonempty = value: builtins.isString value && builtins.match "[[:space:]]*" value == null;
in
lib.concatMap (
  entry:
  let
    inherit (entry) path pin;
  in
  if pin == null then
    [ "`${path}` needs `passthru.updatePin = { };` (or `updatePin.exempt` with a reason)" ]
  else if !builtins.isAttrs pin then
    [ "`${path}`: updatePin must be an attribute set" ]
  else
    map (key: "`${path}`: unknown updatePin key `${key}`") (
      lib.subtractLists knownKeys (builtins.attrNames pin)
    )
    ++ lib.optional (
      pin ? exempt && (pin ? args || pin ? bump || pin ? verify)
    ) "`${path}`: exempt cannot be combined with args/bump/verify"
    ++ lib.optional (
      pin ? bump && pin ? args
    ) "`${path}`: bump cannot be combined with nix-update args"
    ++ lib.optional (
      allowCooldown && pin ? cooldown && pin.cooldown != false
    ) "`${path}`: updatePin.cooldown can only be `false`"
    ++ lib.concatMap (
      key: lib.optional (
        pin ? ${key} && !nonempty pin.${key}
      ) "`${path}`: updatePin.${key} must be a nonempty string"
    ) strings
)
