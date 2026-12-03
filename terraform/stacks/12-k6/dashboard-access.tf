# Viewing is independent of the operator's shell/run-command permissions.
resource "aws_ssm_document" "dashboard" {
  name          = "${local.name}-dashboard"
  document_type = "Session"
  content = jsonencode({
    schemaVersion = "1.0"
    description   = "k6 dashboard only: localhost port 5665 on the selected runner"
    sessionType   = "Port"
    parameters = {
      localPortNumber = {
        type           = "String"
        default        = "15665"
        description    = "Local PC port; remote destination is fixed"
        allowedPattern = "^([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5])$"
      }
    }
    properties = {
      portNumber      = "5665"
      localPortNumber = "{{ localPortNumber }}"
      type            = "LocalPortForwarding"
    }
  })
}

resource "aws_iam_policy" "dashboard_viewer" {
  count       = var.runner_enabled ? 1 : 0
  name        = "${local.name}-dashboard-viewer"
  description = "Start only the fixed-port k6 dashboard session; no shell, run command, DB or deployment grants"
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    {
      Sid       = "StartDashboardOnThisRunner", Effect = "Allow", Action = "ssm:StartSession"
      Resource  = "arn:aws:ec2:${var.region}:${var.account_id}:instance/${aws_instance.runner[0].id}"
      Condition = { Bool = { "ssm:SessionDocumentAccessCheck" = "true" } }
    },
    {
      Sid      = "UseFixedDashboardDocument", Effect = "Allow", Action = "ssm:StartSession"
      Resource = "arn:aws:ssm:${var.region}:${var.account_id}:document/${aws_ssm_document.dashboard.name}"
    },
    {
      # A channel still requires the authenticated session token returned by StartSession.
      Sid      = "OpenSessionDataChannel", Effect = "Allow", Action = "ssmmessages:OpenDataChannel"
      Resource = "arn:aws:ssm:${var.region}:${var.account_id}:session/*"
    },
    {
      Sid      = "EndOwnDashboardSession", Effect = "Allow", Action = "ssm:TerminateSession"
      Resource = "arn:aws:ssm:${var.region}:${var.account_id}:session/*"
      Condition = { StringEquals = {
        "ssm:resourceTag/aws:ssmmessages:target-id"  = aws_instance.runner[0].id
        "ssm:resourceTag/aws:ssmmessages:session-id" = "$${aws:userid}"
      } }
    }
  ] })
}

# Attach only to the existing IAM identities selected for dashboard viewing.
resource "aws_iam_group_policy_attachment" "dashboard_viewers" {
  for_each   = var.runner_enabled ? var.dashboard_viewer_group_names : toset([])
  group      = each.value
  policy_arn = aws_iam_policy.dashboard_viewer[0].arn
}
resource "aws_iam_role_policy_attachment" "dashboard_viewers" {
  for_each   = var.runner_enabled ? var.dashboard_viewer_role_names : toset([])
  role       = each.value
  policy_arn = aws_iam_policy.dashboard_viewer[0].arn
}
resource "aws_iam_user_policy_attachment" "dashboard_viewers" {
  for_each   = var.runner_enabled ? var.dashboard_viewer_user_names : toset([])
  user       = each.value
  policy_arn = aws_iam_policy.dashboard_viewer[0].arn
}
