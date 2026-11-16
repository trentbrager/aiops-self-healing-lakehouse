# Non-secret configuration for the demo environment. Committed to git.
# Personal values (emails, owner, state bucket) go in personal.auto.tfvars,
# which is git-ignored. See personal.auto.tfvars.example.

aws_region  = "us-east-1"
name_prefix = "aiops"

locations = [
  { id = "st_paul", name = "St. Paul, MN", latitude = 44.9537, longitude = -93.0900 },
  { id = "minneapolis", name = "Minneapolis, MN", latitude = 44.9778, longitude = -93.2650 },
  { id = "new_york_city", name = "New York City, NY", latitude = 40.7128, longitude = -74.0060 },
  { id = "los_angeles", name = "Los Angeles, CA", latitude = 34.0522, longitude = -118.2437 },
]

schedule_expression = "cron(0 6 * * ? *)"
schedule_timezone   = "America/Chicago"
monthly_budget_usd  = 25
