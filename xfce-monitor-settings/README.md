# Monitor settings

This C/GTK utility controls external-monitor brightness and night-mode gamma.
XFCE's `xfsettingsd` owns monitor connection handling and desktop layout.

## XFCE 4.18.2: disconnected desktop space or monitors that will not enable

Check both live geometry and XFCE's effective connection policy:

```sh
xfsettingsd --version
xrandr --query
xfconf-query -c displays -p /Notify
xfconf-query -c displays -p /AutoEnableProfiles
```

In XFCE 4.18.2, `/Notify=0` bypasses the entire RandR screen-change handler.
This includes refreshing the output cache, disabling disconnected outputs,
reenabling the internal display, and selecting saved profiles. Consequently,
`AutoEnableProfiles=true` alone does not enable automatic recovery. The stale
cache also matters when applying a layout through XFCE.

The version-pinned [upstream implementation](https://github.com/xfce-mirror/xfce4-settings/blob/xfce4-settings-4.18.2/xfsettingsd/displays.c#L478)
contains the gate; startup profile selection has the same condition near line
269. This is version-specific behavior, not evidence that every display failure
has the same cause.

For automatic profile selection with extension to the right when no profile
matches, set the built-in policy rather than installing a competing daemon:

```sh
xfconf-query -c displays -p /Notify -s 3
xfconf-query -c displays -p /AutoEnableProfiles -s true
```

Back up `~/.config/xfce4/xfconf/xfce-perchannel-xml/displays.xml` before changing
profiles. Change live settings through `xfconf-query` or the Display dialog,
not by overwriting the XML while `xfconfd` is running. Record the original
policy values so the policy change can be reversed independently of layouts.

If immediate recovery is required, inspect connected outputs and their modes
before using `xrandr`. Keep a working display enabled until the replacements
verify. Connector names can change on hybrid graphics systems; do not blindly
reuse old names. Check for zero scale values in a failed saved configuration;
normal unscaled outputs use `Scale/X=1` and `Scale/Y=1`.

Do not treat editing `Default` or `Fallback` active flags as a hotplug fix.
They describe layouts; they do not enable connection handling. Preserve named
profiles for the user's external-monitor arrangement.

## Workstation connection policy

Keep one saved profile for each connected-monitor combination. The internal
panel counts as connected even when its output is disabled, so include its
EDID in every profile. Include only the external monitors present in that
combination; an absent monitor must not remain as an inactive profile member.

| Connected external monitors | Active layout |
| --- | --- |
| LG and BenQ | LG at 0,0; BenQ primary at 2560,0; both 2560×1440 |
| LG only | LG primary at 0,0, 2560×1440 |
| BenQ only | BenQ primary at 0,0, 2560×1440 |
| Neither | Laptop primary at 0,0, 1920×1200 |

The laptop is disabled in the external-monitor profiles and explicitly enabled
in the laptop-only profile, regardless of its previous state. Set unit scale
on every output. Preserve the external monitors' working refresh rate.

XFCE 4.18.2 matches profiles by the exact set of connected EDIDs and applies a
profile automatically only when there is one match. Avoid duplicate profiles
for the same combination. Its layout application still uses connector names;
if a GPU/provider change renames connectors, revalidate the saved output names.
See the [profile matcher](https://github.com/xfce-mirror/xfce4-settings/blob/xfce4-settings-4.18.2/common/display-profiles.c).

These profiles persist in the user's XFCE configuration. This package records
the policy and recovery procedure, not a copy of machine-specific display XML.

## Acceptance checks

1. Confirm the intended connected monitors are active at the expected modes,
   positions and primary designation using `xrandr --query`.
2. Apply the saved external-monitor profile through XFCE and verify the live
   geometry again; a successful direct `xrandr` command alone is insufficient.
3. Physically disconnect or switch away both external monitors. Confirm the
   laptop becomes active and no disconnected output retains active geometry.
4. Reconnect the monitors and confirm the saved layout returns automatically.
5. Check a staggered reconnect and suspend/resume when practical.

For the workstation policy, test both removal orders and both addition orders:
dual → LG-only → laptop → BenQ-only → dual, then dual → BenQ-only → laptop
→ LG-only → dual. Each remaining/returning external must use 2560×1440; the
sole display must be usable at the origin with no phantom desktop space.

Software-disabling an output does not simulate a physical disconnect. Static
configuration comparisons cannot establish hotplug regression safety. Report
unperformed transition checks explicitly.
