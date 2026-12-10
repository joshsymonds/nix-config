locals {
  allowed_instance_types = [
    "c8a.medium", "c8a.large", "c8a.xlarge", "c8a.2xlarge", "c8a.4xlarge", "c8a.8xlarge", "c8a.12xlarge", "c8a.16xlarge",
    "m8a.medium", "m8a.large", "m8a.xlarge", "m8a.2xlarge", "m8a.4xlarge", "m8a.8xlarge", "m8a.12xlarge", "m8a.16xlarge",
    "r8a.medium", "r8a.large", "r8a.xlarge", "r8a.2xlarge", "r8a.4xlarge", "r8a.8xlarge", "r8a.12xlarge", "r8a.16xlarge",
    # The orrery-gate box's other 64-vCPU x86 spot pools: c8a.16xlarge spot is scarce and reclaimed within minutes, so
    # the box is tried across these too. The Intel types are allowed but not in the class (32 cores with hyperthreads).
    "c7a.16xlarge", "m7a.16xlarge", "r7a.16xlarge", "c8i.16xlarge", "c7i.16xlarge",
    "g4dn.xlarge", "g4dn.2xlarge", "g4dn.4xlarge", "g6.xlarge", "g6.2xlarge",
  ]
}

resource "aws_iam_user" "launcher" {
  name = "ec2-fleet-launcher"
}

data "aws_iam_policy_document" "launcher" {
  # Read-only describes and pricing lookups.
  statement {
    sid       = "Read"
    effect    = "Allow"
    actions   = ["ec2:Describe*", "ebs:ListSnapshotBlocks"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = local.fleet_regions
    }
  }

  statement {
    sid       = "PricingGetProducts"
    effect    = "Allow"
    actions   = ["pricing:GetProducts"]
    resources = ["*"]
  }

  # Month-to-date spend against the fleet budget, for callers that pace launches.
  statement {
    sid       = "ViewFleetBudget"
    effect    = "Allow"
    actions   = ["budgets:ViewBudget"]
    resources = [aws_budgets_budget.fleet.arn]
  }

  # Spot placement scores are region-scoped, so they follow the Read region condition.
  statement {
    sid       = "SpotPlacementScores"
    effect    = "Allow"
    actions   = ["ec2:GetSpotPlacementScores"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = local.fleet_regions
    }
  }

  # Launch: instances must carry fleet=ec2 and an allowlisted type, whether run-instances
  # starts them (on-demand) or an instant EC2 Fleet request does (spot). CreateFleet is
  # authorized against the instance, volume, image, subnet and launch-template resources
  # of the request (Service Authorization Reference, Amazon EC2, CreateFleet), and EC2
  # Fleet launches its instances with RunInstances as the caller, so the launch statements
  # allow both actions, as Karpenter's controller policy does. The instance's tags ride on
  # the request as well as in its launch template, so aws:RequestTag sees them for
  # RunInstances.
  statement {
    sid       = "LaunchInstance"
    effect    = "Allow"
    actions   = ["ec2:RunInstances"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2"]
    }

    condition {
      test     = "StringEquals"
      variable = "ec2:InstanceType"
      values   = local.allowed_instance_types
    }
  }

  statement {
    sid       = "LaunchVolume"
    effect    = "Allow"
    actions   = ["ec2:RunInstances"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:volume/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2"]
    }
  }

  # CreateFleet's own check of the instance and volume resources carries neither
  # aws:RequestTag nor ec2:InstanceType (a refused request's decoded authorization context,
  # 2026-12-10, held only the resource ARN keys), so a conditioned statement never matches
  # it. The fleet's instances are still launched by RunInstances as the caller, which the
  # LaunchInstance and LaunchVolume conditions above govern.
  statement {
    sid     = "CreateFleetInstanceVolume"
    effect  = "Allow"
    actions = ["ec2:CreateFleet"]
    resources = flatten([for r in local.fleet_regions : [
      "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:instance/*",
      "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:volume/*",
    ]])
  }

  statement {
    sid       = "LaunchSecurityGroup"
    effect    = "Allow"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = [for sg in aws_security_group.fleet : sg.arn]
  }

  statement {
    sid       = "LaunchOwnImage"
    effect    = "Allow"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}::image/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:Owner"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # The launcher never tags a spot instance request, so EC2 does not evaluate the
  # spot-instances-request resource and it needs no statement ("Example policies to control
  # access to the Amazon EC2 API", Work with Spot Instances).
  statement {
    sid     = "LaunchNetwork"
    effect  = "Allow"
    actions = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = flatten([for r in local.fleet_regions : [
      "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:subnet/*",
      "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:network-interface/*",
    ]])
  }

  # The EC2 Fleet request itself, tagged fleet=ec2 (the fleet resource of CreateFleet
  # takes aws:RequestTag).
  statement {
    sid       = "CreateFleetRequest"
    effect    = "Allow"
    actions   = ["ec2:CreateFleet"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:fleet/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2"]
    }
  }

  # A spot launch makes a launch template for its one fleet request and deletes it once the
  # request returns. The template is made only tagged fleet=ec2, and only a fleet=ec2
  # template can be launched from or deleted (Amazon EC2 User Guide, "IAM permissions
  # required for Amazon EC2 launch templates", and the launch template examples in
  # "Example policies to control access to the Amazon EC2 API").
  statement {
    sid       = "CreateFleetLaunchTemplate"
    effect    = "Allow"
    actions   = ["ec2:CreateLaunchTemplate"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:launch-template/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2"]
    }
  }

  statement {
    sid       = "LaunchFromFleetLaunchTemplate"
    effect    = "Allow"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:launch-template/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/fleet"
      values   = ["ec2"]
    }
  }

  statement {
    sid       = "DeleteFleetLaunchTemplate"
    effect    = "Allow"
    actions   = ["ec2:DeleteLaunchTemplate"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:launch-template/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/fleet"
      values   = ["ec2"]
    }
  }

  # Tagging, only as part of creating a resource: the instances and volumes of a launch,
  # an EC2 Fleet request, a launch template, and a base image.
  statement {
    sid     = "CreateTagsOnCreate"
    effect  = "Allow"
    actions = ["ec2:CreateTags"]
    resources = flatten([for r in local.fleet_regions : [
      "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:*/*",
      "arn:aws:ec2:${r}::image/*",
      "arn:aws:ec2:${r}::snapshot/*",
    ]])

    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances", "CreateFleet", "CreateLaunchTemplate", "RegisterImage"]
    }
  }

  # Base image upload: snapshot start, blocks, completion, and registration.
  statement {
    sid       = "StartSnapshotBase"
    effect    = "Allow"
    actions   = ["ebs:StartSnapshot"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}::snapshot/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2-base"]
    }
  }

  # StartSnapshot is the only action that can tag a snapshot on create.
  statement {
    sid       = "TagSnapshotOnStartBase"
    effect    = "Allow"
    actions   = ["ec2:CreateTags"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}::snapshot/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/fleet"
      values   = ["ec2-base"]
    }

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["fleet"]
    }
  }

  statement {
    sid    = "UploadSnapshotAndRegister"
    effect = "Allow"
    actions = [
      "ebs:PutSnapshotBlock",
      "ebs:CompleteSnapshot",
      "ec2:RegisterImage",
    ]
    resources = flatten([for r in local.fleet_regions : [
      "arn:aws:ec2:${r}::snapshot/*",
      "arn:aws:ec2:${r}::image/*",
    ]])
  }

  # Cleanup is limited to base-tagged images and snapshots.
  statement {
    sid     = "CleanupBaseImage"
    effect  = "Allow"
    actions = ["ec2:DeregisterImage", "ec2:DeleteSnapshot"]
    resources = flatten([for r in local.fleet_regions : [
      "arn:aws:ec2:${r}::image/*",
      "arn:aws:ec2:${r}::snapshot/*",
    ]])

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/fleet"
      values   = ["ec2-base"]
    }
  }

  # Terminate only fleet=ec2 instances.
  statement {
    sid       = "TerminateFleetInstances"
    effect    = "Allow"
    actions   = ["ec2:TerminateInstances"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/fleet"
      values   = ["ec2"]
    }
  }

  # Read the console output of fleet=ec2 instances only.
  statement {
    sid       = "GetFleetConsoleOutput"
    effect    = "Allow"
    actions   = ["ec2:GetConsoleOutput"]
    resources = [for r in local.fleet_regions : "arn:aws:ec2:${r}:${data.aws_caller_identity.current.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/fleet"
      values   = ["ec2"]
    }
  }

  # Pass the cache role to EC2 only.
  statement {
    sid       = "PassFleetCacheRole"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.fleet_cache.arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
}

# Customer managed, not inline: IAM caps user inline policies at 2,048 characters.
resource "aws_iam_policy" "launcher" {
  name   = "ec2-fleet-launcher"
  policy = data.aws_iam_policy_document.launcher.json
}

resource "aws_iam_user_policy_attachment" "launcher" {
  user       = aws_iam_user.launcher.name
  policy_arn = aws_iam_policy.launcher.arn
}

resource "aws_iam_access_key" "launcher" {
  user = aws_iam_user.launcher.name
}

# EC2 Fleet's service-linked role, AWSServiceRoleForEC2Fleet (Amazon EC2 User Guide, "EC2
# Fleet prerequisites"). The guide says an instant fleet, the only kind the launcher makes,
# does not require it; it is made here because the launcher cannot create roles, so any
# fleet request that does need it finds it in place. In an account that already has the
# role, import it first:
#   tofu import aws_iam_service_linked_role.ec2_fleet \
#     arn:aws:iam::<account>:role/aws-service-role/ec2fleet.amazonaws.com/AWSServiceRoleForEC2Fleet
resource "aws_iam_service_linked_role" "ec2_fleet" {
  aws_service_name = "ec2fleet.amazonaws.com"
}
