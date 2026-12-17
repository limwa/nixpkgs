# The `splicedPackages' package set, and its use by `callPackage`
#
# The `buildPackages` pkg set is a new concept, and the vast majority package
# expression (the other *.nix files) are not designed with it in mind. This
# presents us with a problem with how to get the right version (build-time vs
# run-time) of a package to a consumer that isn't used to thinking so cleverly.
#
# The solution is to splice the package sets together as we do below, so every
# `callPackage`d expression in fact gets both versions. Each derivation (and
# each derivation's outputs) consists of the run-time version, augmented with
# a `__spliced.buildHost` field for the build-time version, and
# `__spliced.hostTarget` field for the run-time version.
#
# For performance reasons, rather than uniformally splice in all cases, we only
# do so when `pkgs` and `buildPackages` are distinct. The `actuallySplice`
# parameter there the boolean value of that equality check.
lib: pkgs: actuallySplice:

let
  inherit (lib.customisation) mapCrossIndex renameCrossIndexFrom;
  inherit (lib) mapAttrs;

  spliceReal =
    inputs:
    let
      mash =
        # Other pkgs sets
        inputs.buildBuild
        // inputs.buildTarget
        // inputs.hostHost
        // inputs.targetTarget
        # The same pkgs sets one probably intends
        // inputs.buildHost
        // inputs.hostTarget;
      merge =
        name: defaultValue:
        let
          # `or {}` is for the non-derivation attsert splicing case, where `{}` is the identity.
          value' = mapCrossIndex (x: x.${name} or { }) inputs;

          augmentedValue = defaultValue // {
            __spliced = lib.filterAttrs (k: v: inputs.${k} ? ${name}) value';
          };
          # Get the set of outputs of a derivation. If one derivation fails to
          # evaluate we don't want to diverge the entire splice, so we fall back
          # on {}
          tryGetOutputs =
            value0:
            let
              inherit (builtins.tryEval value0) success value;
            in
            getOutputs (lib.optionalAttrs success value);
          getOutputs =
            value: lib.genAttrs (value.outputs or (lib.optional (value ? out) "out")) (output: value.${output});
          outputNames = defaultValue.outputs or (lib.optional (defaultValue ? out) "out");
          outputSplice = spliceReal (
            mapCrossIndex tryGetOutputs value' // { hostTarget = getOutputs value'.hostTarget; }
          );
        in
        # The derivation along with its outputs, which we recur
        # on to splice them together.
        if lib.isDerivation defaultValue then
          augmentedValue // lib.genAttrs outputNames (out: outputSplice.${out})
        else if lib.isAttrs defaultValue then
          spliceReal value'
        else
          # Don't be fancy about non-derivations. But we could have used used
          # `__functor__` for functions instead.
          defaultValue;
    in
    mapAttrs merge mash;

  splicePackages =
    {
      pkgsBuildBuild,
      pkgsBuildHost,
      pkgsBuildTarget,
      pkgsHostHost,
      pkgsHostTarget,
      pkgsTargetTarget,
    }@args:
    if actuallySplice then spliceReal (renameCrossIndexFrom "pkgs" args) else pkgsHostTarget;

  splicedPackages =
    splicePackages {
      inherit (pkgs)
        pkgsBuildBuild
        pkgsBuildHost
        pkgsBuildTarget
        pkgsHostHost
        pkgsHostTarget
        pkgsTargetTarget
        ;
    }
    // {
      # These should never be spliced under any circumstances
      inherit (pkgs)
        pkgsBuildBuild
        pkgsBuildHost
        pkgsBuildTarget
        pkgsHostHost
        pkgsHostTarget
        pkgsTargetTarget
        buildPackages
        pkgs
        targetPackages
        ;
    };

  pkgsForCall = if actuallySplice then splicedPackages else pkgs;

in

{
  inherit splicePackages;

  # We use `callPackage' to be able to omit function arguments that can be
  # obtained from `pkgs` or `buildPackages`.
  # Use `newScope' for sets of packages in `pkgs' (see e.g. `gnome' below).
  callPackage = pkgs.newScope { };

  callPackages = lib.callPackagesWith pkgsForCall;

  newScope = extra: lib.callPackageWith (pkgsForCall // extra);

  pkgs = if actuallySplice then splicedPackages // { recurseForDerivations = false; } else pkgs;

  # prefill 2 fields of the function for convenience
  makeScopeWithSplicing = lib.makeScopeWithSplicing splicePackages pkgs.newScope;
  makeScopeWithSplicing' = lib.makeScopeWithSplicing' {
    inherit splicePackages;
    inherit (pkgs) newScope;
  };

  # generate 'otherSplices' for 'makeScopeWithSplicing'
  generateSplicesForMkScope = lib.generateSplicesFrom pkgs;

  # A local root for spliced scopes that have no attribute path in `pkgs`,
  # such as scopes defined inside a package. The root is built once in every
  # stage with `f`, and works like an extension of `pkgs`:
  #
  # - Its members are spliced: its other copies are the other stages' roots.
  # - Its `callPackage` provides a `generateSplicesForMkScope` that finds a
  #   scope's copies by its path from the root.
  # - Its `callPackage` provides a `makeScopeWithSplicing'` built on the
  #   root's `newScope`, so the scopes it makes see the root's members. As
  #   with `pkgs`, a nested scope only sees its enclosing scope if it's given
  #   that scope's `newScope`.
  # - Its `callPackage` provides `localPackages`, the root's copies in the
  #   package sets next to this one (`localPackages.pkgsBuildHost`, ...), for
  #   code that has to name a copy explicitly instead of relying on splicing.
  #
  # ```nix
  # (makeLocalSplicingRoot (root: {
  #   tools = root.callPackage (
  #     { makeScopeWithSplicing', generateSplicesForMkScope }:
  #     makeScopeWithSplicing' {
  #       otherSplices = generateSplicesForMkScope [ "tools" ];
  #       f = self: { ... };
  #     }
  #   ) { };
  # })).tools
  # ```
  #
  # N.B. overriding the root itself does not reach the
  # `makeScopeWithSplicing'` it provides; make overrides inside `f` instead.
  makeLocalSplicingRoot =
    f:
    lib.fixAcrossStages pkgs (
      rootIn: stage:
      let
        roots = lib.mapCrossIndex rootIn (lib.renameCrossIndexFrom "pkgs" stage);
      in
      lib.makeScopeWithSplicing' { inherit (stage) splicePackages newScope; } {
        otherSplices = lib.renameCrossIndexTo "self" roots;
        keep =
          self:
          let
            localPackages = lib.renameCrossIndexTo "pkgs" roots // {
              pkgsHostTarget = self;
            };
          in
          {
            inherit localPackages;
            generateSplicesForMkScope = lib.generateSplicesFrom localPackages;
          };
        extra = _: {
          makeScopeWithSplicing' = lib.makeScopeWithSplicing' {
            inherit (stage) splicePackages;
            inherit (rootIn stage) newScope;
          };
        };
        inherit f;
      }
    );

  # Haskell package sets need this because they reimplement their own
  # `newScope`.
  __splicedPackages =
    if actuallySplice then splicedPackages // { recurseForDerivations = false; } else pkgs;
}
