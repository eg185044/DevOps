# Submission evidence

Save each item here after the real AWS run. Remove the AWS account ID,
IPs you consider private, and any secret before committing.

| File | Where it comes from |
|---|---|
| `01-terraform-plan.txt` | Jenkins `1-create-ec2` -> Build Artifacts -> `tfplan.txt` (+ screenshot of the Approve step) |
| `02-terraform-apply.txt` | Build Artifacts -> `tfapply.txt` ("Apply complete! Resources: 41 added") |
| `03-terraform-output.txt` | Build Artifacts -> `tf-outputs.txt` |
| `04-ansible-playbook.txt` | Build Artifacts -> `ansible-deploy.txt` (PLAY RECAP, `failed=0` on frontend/backend/worker) |
| `05-http-*.png` | Browser: `http://<NLB>/` and `/api/health`; `curl -i` of `/health`, `/api/db/events`, `/api/s3/upload` (README "How to verify") |
| `06-aws-console-*.png` | EC2 list (4 running, tags), VPC/subnets, security-group inbound rules, RDS "Available", S3 object in `cv-events/`, SNS subscription "Confirmed", NLB target "healthy", EventBridge schedules |
| `07-sns-email.png` | The notification e-mail from `/api/sns/publish` |
| `08-jenkins-*.png` | Stage view of `final_aws_devops_project` (CI), `1-create-ec2`, `4-stop-ec2`, `3-start-ec2`, `2-remove-ec2` |
