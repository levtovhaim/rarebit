# 0181. Plan artifacts also hide the code's literals of marked values

- **Status:** accepted
- **Date:** 2026-12-15
- **Deciders:** platform owner
- **Supersedes in part:** [0179](0179-plan-artifacts-hide-what-terraform-marks-sensitive.md) (its consequence that a literal written in the code stays in the JSON's `configuration`)

## Context

ADR 0179's filter (`ci/tf-plan-redact.jq`) hides every value Terraform marks sensitive in the plan artifact's JSON, and accepts that "a literal written in the code stays in the JSON's `configuration`, as it is in git".

A real plan (Terraform 1.17.2, never applied) shows what that leaves. `configuration` keeps, in clear, the code's literal (`constant_value`) in four places where a declaration or a mark says the value is sensitive. The plan's text hides each value, and the filter hid each one everywhere else in the JSON:

- the default of a variable declared `sensitive`, at the root or in a module;
- the literal of an output declared `sensitive`, at the root or in a module;
- the literal a module call passes to a variable the module declares `sensitive`;
- the literal for a resource argument its provider marks sensitive (`local_sensitive_file`'s `content` in the test; an SSM parameter's `value` would be one here).

"As it is in git" holds for a literal typed in a `.tf` file, but the code a plan runs isn't always what is in git: a Terragrunt `generate` block can write a value from the environment into it. Either way, the artifact then shows what the comment hides. None of the 8 planned units has such a literal today: they declare no sensitive variable or output, and the two provider-marked arguments their types have aren't set (ADR 0179's Context).

## Decision

- **The filter also hides, in `configuration` only, each literal a declaration or a type's marks cover:**
  - the `default` of a variable declared sensitive, and the literal in the `expression` of an output declared sensitive, at the root and in every module;
  - a module call's literal for a variable its module declares sensitive;
  - a resource's or data source's literal for an argument its type's instances mark. The marks of every instance of a type are taken together: from the planned values, the prior state, the changes, the drift and the deferred changes, in every module.
- **A literal of which only a part is marked** (a map, a nested block) is hidden whole. It becomes `(sensitive value)`, as elsewhere.
- **References, and every other literal, stay.** The new rules touch `configuration` only, so Infracost's input is otherwise the same: on the real plan, the old and new filters' output differs only in `configuration`.
- **`configuration` fails closed too.** The job fails, naming the part, never a value, on any of these that the rules weren't reviewed for:
  - a field of `configuration`, of any module, or of a resource, module call, output or variable in it;
  - a resource mode;
  - a part not shaped as Terraform writes it.

  The reviewed set is what Terraform 1.17.2 writes:
  - `configuration`: `provider_config` and `root_module`;
  - each module: `module_calls`, `outputs`, `resources` and `variables`;
  - resource modes: `managed` and `data` (ephemeral resources aren't in it).

  The fields of each resource, module call, output and variable are listed in the filter. A literal can only be in `expressions`, an output's `expression`, a variable's `default` and a resource's `provisioners`; the other fields are names, addresses, references and flags. Two real plans pass. One has moved and check blocks, provisioners, `count`, `for_each`, `depends_on`, a data source, nested modules, a registry module, and a sensitive variable and output. The pull request's own plan job runs every planned unit through the filter.
- **Tests** (`ci/test-tf-plan-redact.sh`) cover:
  - each place, at the root, in a module and two module calls down;
  - a reference stays;
  - a type marked in another module, in the prior state, in a change and in a deferred change;
  - a provider block's literal stays, and so does a value outside `configuration` shaped like a variable;
  - a plan with no marks comes out unchanged;
  - each unreviewed field, mode and shape fails, naming it, never the value.

  On ADR 0179's filter, the 44 new checks fail.

## Alternatives considered

| Option | Why not |
|---|---|
| Hide every literal in `configuration` | Changes what no mark covers (instance types, sizes, names), against ADR 0179's rule that only marked values change, so the cost estimate's input stays the same |
| Drop `configuration` from the JSON | The same, for the whole section; and it is the only place a module call's arguments are |
| Follow references, and hide a literal whose value reaches a marked argument (through `var.x` or `each.value`) | Re-implements Terraform's evaluation in jq (module inputs, `for_each`, expressions mixing literals and references), a large and fragile filter for literals that are in the code as written |
| Read each provider's schema (`terraform providers schema -json`) for its sensitive arguments | Would also cover a type with no instance in the plan, but runs one more Terraform command per unit with the plan role, and parses each provider's whole schema; the instances' marks are already in the plan |

## Consequences

- **Good:** a literal that a variable's or output's declaration, a module's declaration of its input, or a provider's mark says is sensitive is hidden in the JSON, as its value is in the plan's text.
- **Bad / risks:**
  - **A literal that reaches a marked value only through a reference stays**, as it is in the code. Examples:
    - a module call's literal for a variable the module doesn't declare sensitive, which the module then passes to a sensitive argument;
    - a variable's default when the variable isn't declared sensitive;
    - a `for_each` literal read through `each.value`.

    The plan's text hides the value where it lands, not the literal. Declaring the variable sensitive closes the first two.
  - **Some literals carry no mark anywhere in the JSON**, so they stay too:
    - a `provider` block's arguments, and a provisioner's;
    - the arguments of a resource type with no instance in the plan (`count = 0` everywhere);
    - a write-only argument its provider doesn't also mark sensitive (not checked for the AWS provider).

    Secrets don't belong in any of these: they come from the environment or SSM, as write-only or ephemeral values (ADRs 0042, 0110).
  - **Over-hiding, in `configuration` only.** A literal of which only a part is marked is hidden whole, unmarked parts included. And marks are per type: an argument marked in one instance, by its provider or by a sensitive variable it was set from, hides that argument's literal in every instance of the type.
  - **A newer Terraform that adds a part of `configuration`, or code that uses a block the reviewed set doesn't cover, fails the plan job** until the filter is reviewed for it, as a new top-level field already does (ADR 0179).

## How we'll know it was right

- A plan artifact's JSON holds no literal that a declaration or a type's marks cover.
- The Infracost comment on an infrastructure pull request is unchanged.
