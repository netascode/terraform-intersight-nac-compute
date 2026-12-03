from nac_validate import RuleBase, Violation


class Rule(RuleBase):
    id = "306"
    description = "Verify the built-in 'default' organization is never treated as managed"
    severity = "HIGH"

    title = "DEFAULT ORGANIZATION IS MANAGED"
    affected_items_label = "Organizations"
    explanation = """\
Intersight ships with an organization named 'default', which can't be
created, renamed or deleted. An organization is managed by default, so the
'default' organization must set 'managed: false'. Its policies, pools,
templates and profiles are still managed."""
    recommendation = """\
Set 'managed: false' on the 'default' organization:

  compute:
    intersight:
      organizations:
        - name: default
          managed: false"""

    @classmethod
    def match(cls, inventory):
        violations = []
        intersight = (inventory.get("compute") or {}).get("intersight") or {}
        for org in intersight.get("organizations") or []:
            if org.get("name") == "default" and org.get("managed", True) is not False:
                violations.append(
                    Violation(
                        message="the built-in 'default' organization must set 'managed: false'",
                        path="compute.intersight.organizations[name=default].managed",
                        details={"organization": "default", "managed": org.get("managed")},
                    )
                )
        return violations
