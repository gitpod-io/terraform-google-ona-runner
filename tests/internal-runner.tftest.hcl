# Ephemeral resource schemas require real providers, even with resource overrides.
# Data reads are overridden below; these plan tests use no cloud credentials.
provider "google" {
  project      = "runner-project"
  access_token = "unused-plan-test-token"
}
provider "google-beta" {
  project      = "runner-project"
  access_token = "unused-plan-test-token"
}
mock_provider "cloudinit" {}
mock_provider "null" {}
mock_provider "random" {}
mock_provider "time" {}
provider "tls" {}

override_data {
  target = data.google_project.current
  values = {
    number = "123456789012"
  }
}

override_data {
  target = data.google_compute_subnetwork.runner_subnet
  values = {
    ip_cidr_range = "10.0.0.0/24"
  }
}

variables {
  project_id         = "runner-project"
  runner_id          = "00000000-0000-4000-8000-000000000001"
  runner_name        = "test-runner"
  runner_domain      = "runner.example.com"
  runner_token       = "test-token"
  region             = "us-central1"
  zones              = ["us-central1-a"]
  vpc_name           = "runner-vpc"
  runner_subnet_name = "runner-subnet"
  certificate_id     = "projects/runner-project/locations/global/certificates/test"

  pre_created_service_accounts = {
    runner              = "runner@runner-project.iam.gserviceaccount.com"
    environment_vm      = "environment@runner-project.iam.gserviceaccount.com"
    proxy_vm            = "proxy-vm@runner-project.iam.gserviceaccount.com"
    attach_iam_policies = true
  }
}

override_resource {
  target          = google_compute_address.internal_runner[0]
  override_during = plan
  values = {
    address = "10.0.0.10"
    id      = "projects/runner-project/regions/us-central1/addresses/test-runner-internal-0"
  }
}

override_resource {
  target          = google_compute_address.internal_runner[1]
  override_during = plan
  values = {
    address = "10.0.0.11"
    id      = "projects/runner-project/regions/us-central1/addresses/test-runner-internal-1"
  }
}

override_resource {
  target          = tls_self_signed_cert.internal_runner[0]
  override_during = plan
  values = {
    cert_pem = "current-public-certificate"
  }
}

override_resource {
  target          = google_secret_manager_secret.internal_runner_tls["tls"]
  override_during = plan
  values = {
    id = "projects/runner-project/secrets/00000000-0000-4000-8000-000000000001-internal-llm-tls"
  }
}

override_resource {
  target          = google_secret_manager_secret_version.internal_runner_tls[0]
  override_during = plan
  values = {
    version = "7"
  }
}

override_resource {
  target          = google_compute_ssl_policy.proxy[0]
  override_during = plan
  values = {
    self_link = "https://www.googleapis.com/compute/v1/projects/runner-project/global/sslPolicies/test-runner-proxy-tls"
  }
}

run "disabled_by_default" {
  command = plan

  assert {
    condition = (
      length(google_compute_address.internal_runner) == 0 &&
      length(google_compute_region_per_instance_config.internal_runner) == 0 &&
      length(google_compute_region_autoscaler.runner) == 1 &&
      length(google_dns_managed_zone.internal_runner) == 0 &&
      length(google_dns_record_set.internal_runner) == 0 &&
      length(google_compute_firewall.allow_environments_to_internal_runner) == 0 &&
      length(output.internal_runner_ips) == 0 &&
      output.internal_runner_hostname == null &&
      length(google_secret_manager_secret.internal_runner_tls) == 0 &&
      length(google_secret_manager_secret_version.internal_runner_key) == 0 &&
      length(google_secret_manager_secret_version.internal_runner_tls) == 0 &&
      length(tls_self_signed_cert.internal_runner) == 0 &&
      length(google_secret_manager_secret_iam_member.internal_runner_tls) == 0 &&
      local.internal_runner_endpoint_configuration == null
    )
    error_message = "Default deployments must not reserve runner IPs or create private DNS."
  }

  assert {
    condition = (
      length(data.cloudinit_config.proxy) == 1 &&
      length(google_compute_instance_template.proxy) == 1 &&
      length(google_compute_region_instance_group_manager.proxy) == 1 &&
      length(google_compute_region_autoscaler.proxy) == 1 &&
      length(google_compute_backend_service.proxy) == 1 &&
      length(google_compute_ssl_policy.proxy) == 1 &&
      one(google_compute_ssl_policy.proxy).post_quantum_key_exchange == "ENABLED" &&
      one(google_compute_target_ssl_proxy.proxy).ssl_policy == one(google_compute_ssl_policy.proxy).self_link &&
      length(null_resource.health_validation_external) == 1 &&
      length(null_resource.health_validation_restricted) == 0 &&
      contains(one([for rule in google_compute_firewall.deny_environments_to_services.deny : rule if rule.protocol == "tcp"]).ports, "4430") &&
      local.runner_proxy_domain == "runner.example.com" &&
      local.proxy_vm_sa_email == "proxy-vm@runner-project.iam.gserviceaccount.com"
    )
    error_message = "Default deployments must retain the proxy and external load balancer path."
  }

  assert {
    condition = (
      coalesce(one(google_compute_region_instance_group_manager.runner["default"].update_policy).instance_redistribution_type, "PROACTIVE") == "PROACTIVE" &&
      one(google_compute_region_instance_group_manager.runner["default"].update_policy).minimal_action == "REPLACE" &&
      one(google_compute_region_instance_group_manager.runner["default"].update_policy).max_surge_fixed == 2 &&
      one(google_compute_region_instance_group_manager.runner["default"].update_policy).max_unavailable_fixed == 0 &&
      coalesce(one(google_compute_region_instance_group_manager.runner["default"].update_policy).replacement_method, "SUBSTITUTE") == "SUBSTITUTE" &&
      output.runner_instance_group_name == "test-runner-group" &&
      local.runner_target_instances == 1
    )
    error_message = "Default deployments must retain the existing autoscaled, surge-first runner MIG policy."
  }
}

run "private_runner_addresses" {
  command = plan

  variables {
    restrict_ingress = true
  }

  assert {
    condition = length(google_compute_address.internal_runner) == 2 && alltrue([
      for address in google_compute_address.internal_runner :
      address.address_type == "INTERNAL" &&
      address.project == "runner-project" &&
      address.region == "us-central1" &&
      address.subnetwork == "projects/runner-project/regions/us-central1/subnetworks/runner-subnet"
    ])
    error_message = "Both addresses must be internal reservations in the runner's project, region, and subnet."
  }

  assert {
    condition = (
      length(google_compute_region_per_instance_config.internal_runner) == 2 &&
      length(google_compute_region_autoscaler.runner) == 0 &&
      alltrue([
        for index, instance in google_compute_region_per_instance_config.internal_runner :
        instance.project == "runner-project" &&
        instance.region == "us-central1" &&
        instance.region_instance_group_manager == "test-runner-internal-group" &&
        instance.name == "test-runner-internal-${index}" &&
        instance.minimal_action == "REPLACE" &&
        instance.most_disruptive_allowed_action == "REPLACE" &&
        instance.remove_instance_on_destroy &&
        one(one(instance.preserved_state).internal_ip).interface_name == "nic0" &&
        one(one(instance.preserved_state).internal_ip).auto_delete == "NEVER" &&
        one(one(one(instance.preserved_state).internal_ip).ip_address).address ==
        "projects/runner-project/regions/us-central1/addresses/test-runner-internal-${index}"
      ]) &&
      one(google_compute_region_instance_group_manager.runner["internal"].update_policy).instance_redistribution_type == "NONE" &&
      one(google_compute_region_instance_group_manager.runner["internal"].update_policy).minimal_action == "REPLACE" &&
      one(google_compute_region_instance_group_manager.runner["internal"].update_policy).max_surge_fixed == 0 &&
      one(google_compute_region_instance_group_manager.runner["internal"].update_policy).max_unavailable_fixed == 2 &&
      one(google_compute_region_instance_group_manager.runner["internal"].update_policy).replacement_method == "RECREATE" &&
      google_compute_region_instance_group_manager.runner["internal"].target_size == 2 &&
      output.runner_instance_group_name == "test-runner-internal-group" &&
      local.runner_target_instances == 2
    )
    error_message = "The restricted runner MIG must contain two fixed instances using the reserved internal IPs."
  }


  assert {
    condition = (
      length(data.cloudinit_config.proxy) == 0 &&
      length(google_compute_instance_template.proxy) == 0 &&
      length(google_compute_region_instance_group_manager.proxy) == 0 &&
      length(google_compute_region_autoscaler.proxy) == 0 &&
      length(google_compute_backend_service.proxy) == 0 &&
      length(google_compute_backend_service.proxy_http) == 0 &&
      length(google_compute_region_backend_service.proxy_internal) == 0 &&
      length(google_compute_ssl_policy.proxy) == 0 &&
      length(google_compute_global_forwarding_rule.https) == 0 &&
      length(google_compute_global_forwarding_rule.http) == 0 &&
      length(google_compute_forwarding_rule.https_internal) == 0 &&
      length(google_compute_firewall.allow_proxy_to_environments) == 0 &&
      length(google_compute_firewall.allow_proxy_to_runner_backend) == 0 &&
      length(google_compute_firewall.runner_internal_traffic) == 0 &&
      length(google_compute_firewall.proxy_web_traffic) == 0 &&
      length(data.google_compute_subnetworks.internal_lb_proxies) == 0 &&
      length(google_secret_manager_secret_iam_member.proxy_metrics_access) == 0 &&
      length(google_storage_bucket_iam_member.proxy_vm_runner_assets_access) == 0 &&
      length(null_resource.health_validation_external) == 0 &&
      length(null_resource.health_validation_internal) == 0 &&
      length(null_resource.health_validation_restricted) == 1 &&
      local.proxy_vm_sa_email == "" &&
      output.proxy_ip == null &&
      output.load_balancer_ip == null &&
      output.load_balancer_backend_services == null &&
      output.proxy_instance_group_name == null
    )
    error_message = "Restricted deployments must not create proxy, load balancer, or proxy IAM resources."
  }

  assert {
    condition = (
      local.runner_proxy_domain == "" &&
      local.auth_proxy_url == "" &&
      local.internal_runner_endpoint_configuration.endpoint == "https://runner.ona-00000000-0000-4000-8000-000000000001.internal:8089" &&
      !contains(tls_self_signed_cert.auth_proxy.dns_names, local.runner_proxy_domain)
    )
    error_message = "Restricted environments must use the internal runner configuration on port 8089 without proxy-domain or auth-proxy configuration."
  }

  assert {
    condition = (
      length(google_compute_firewall.allow_environments_to_internal_runner) == 1 &&
      google_compute_firewall.allow_environments_to_internal_runner[0].project == "runner-project" &&
      google_compute_firewall.allow_environments_to_internal_runner[0].network == "runner-vpc" &&
      one(google_compute_firewall.allow_environments_to_internal_runner[0].allow).protocol == "tcp" &&
      length(one(google_compute_firewall.allow_environments_to_internal_runner[0].allow).ports) == 1 &&
      contains(one(google_compute_firewall.allow_environments_to_internal_runner[0].allow).ports, "8089") &&
      length(google_compute_firewall.allow_environments_to_internal_runner[0].source_tags) == 1 &&
      contains(google_compute_firewall.allow_environments_to_internal_runner[0].source_tags, "gitpod-type-environment") &&
      length(google_compute_firewall.allow_environments_to_internal_runner[0].target_tags) == 1 &&
      contains(google_compute_firewall.allow_environments_to_internal_runner[0].target_tags, "gitpod-runner") &&
      contains(one([for rule in google_compute_firewall.deny_environments_to_services.deny : rule if rule.protocol == "tcp"]).ports, "4430")
    )
    error_message = "Only environment-tagged VMs must be allowed to reach runner port 8089; auth-proxy port 4430 must remain denied."
  }

  assert {
    condition = (
      google_dns_managed_zone.internal_runner[0].visibility == "private" &&
      google_dns_managed_zone.internal_runner[0].project == "runner-project" &&
      one(google_dns_managed_zone.internal_runner[0].private_visibility_config[0].networks).network_url ==
      "https://www.googleapis.com/compute/v1/projects/runner-project/global/networks/runner-vpc"
    )
    error_message = "The private zone must be visible only to the configured VPC."
  }

  assert {
    condition = (
      google_dns_record_set.internal_runner[0].type == "A" &&
      google_dns_record_set.internal_runner[0].ttl == 10 &&
      google_dns_record_set.internal_runner[0].name == "runner.ona-00000000-0000-4000-8000-000000000001.internal." &&
      toset(google_dns_record_set.internal_runner[0].rrdatas) == toset(["10.0.0.10", "10.0.0.11"]) &&
      toset(output.internal_runner_ips) == toset(["10.0.0.10", "10.0.0.11"]) &&
      output.internal_runner_hostname == "runner.ona-00000000-0000-4000-8000-000000000001.internal"
    )
    error_message = "The runner hostname and outputs must expose both reserved IPs in a runner-specific namespace."
  }
}

run "shared_vpc" {
  command = plan

  variables {
    restrict_ingress = true
    vpc_project_id   = "network-project"
  }

  assert {
    condition = alltrue([
      for address in google_compute_address.internal_runner :
      address.project == "runner-project" &&
      address.subnetwork == "projects/network-project/regions/us-central1/subnetworks/runner-subnet"
    ])
    error_message = "Shared VPC reservations must belong to the runner project and use the host project's subnet."
  }

  assert {
    condition = (
      google_dns_managed_zone.internal_runner[0].project == "runner-project" &&
      one(google_dns_managed_zone.internal_runner[0].private_visibility_config[0].networks).network_url ==
      "https://www.googleapis.com/compute/v1/projects/network-project/global/networks/runner-vpc"
    )
    error_message = "The runner project's private zone must be bound to the Shared VPC host network."
  }

  assert {
    condition = (
      alltrue([
        for index, instance in google_compute_region_per_instance_config.internal_runner :
        one(one(one(instance.preserved_state).internal_ip).ip_address).address ==
        "projects/runner-project/regions/us-central1/addresses/test-runner-internal-${index}"
      ]) &&
      google_compute_firewall.allow_environments_to_internal_runner[0].project == "network-project" &&
      google_compute_firewall.allow_environments_to_internal_runner[0].network == "runner-vpc"
    )
    error_message = "Shared VPC runner instances must use the service-project reservations and host-project firewall."
  }
}

run "tls_identity_and_public_trust" {
  command = plan

  variables {
    restrict_ingress = true
  }

  assert {
    condition = (
      length(google_secret_manager_secret.internal_runner_tls) == 2 &&
      length(google_secret_manager_secret_version.internal_runner_key) == 1 &&
      length(google_secret_manager_secret_version.internal_runner_tls) == 1 &&
      length(tls_self_signed_cert.internal_runner) == 1 &&
      tomap(local.internal_runner_endpoint_configuration) == tomap({
        endpoint           = "https://runner.ona-00000000-0000-4000-8000-000000000001.internal:8089"
        llm_port           = "8089"
        tls_secret         = "00000000-0000-4000-8000-000000000001-internal-llm-tls"
        tls_secret_version = "7"
      }) &&
      google_storage_bucket_object.trust_bundle[0].content == "current-public-certificate"
    )
    error_message = "The runner must receive the internal endpoint configuration and trust its public certificate."
  }

  assert {
    condition = (
      length(google_secret_manager_secret_iam_member.internal_runner_tls) == 1 &&
      google_secret_manager_secret_iam_member.internal_runner_tls[0].secret_id == "projects/runner-project/secrets/00000000-0000-4000-8000-000000000001-internal-llm-tls" &&
      google_secret_manager_secret_iam_member.internal_runner_tls[0].role == "roles/secretmanager.secretAccessor" &&
      google_secret_manager_secret_iam_member.internal_runner_tls[0].member == "serviceAccount:runner@runner-project.iam.gserviceaccount.com"
    )
    error_message = "The TLS identity grant must be scoped to the runner service account and pair secret."
  }
}

run "runner_domain_optional_when_restricted" {
  command = plan

  variables {
    restrict_ingress = true
    runner_domain    = null
  }

  assert {
    condition     = local.runner_proxy_domain == "" && output.internal_runner_hostname != null
    error_message = "Restricted deployments must configure only the internal endpoint and must not set a runner proxy domain."
  }
}

run "restricted_proxy_bypasses_internal_endpoint" {
  command = plan

  variables {
    restrict_ingress = true
    proxy_config = {
      http_proxy  = "http://proxy.example.com:3128"
      https_proxy = "http://proxy.example.com:3128"
      no_proxy    = ".example.internal"
      all_proxy   = ""
    }
  }

  assert {
    condition = (
      local.runner_proxy_domain == "" &&
      strcontains(local.no_proxy, output.internal_runner_hostname)
    )
    error_message = "Restricted proxy configuration must bypass the internal runner hostname without setting a runner proxy domain."
  }
}

run "externally_managed_tls_iam" {
  command = plan

  variables {
    restrict_ingress = true
    pre_created_service_accounts = {
      runner              = "runner@runner-project.iam.gserviceaccount.com"
      environment_vm      = "environment@runner-project.iam.gserviceaccount.com"
      proxy_vm            = "proxy-vm@runner-project.iam.gserviceaccount.com"
      attach_iam_policies = false
    }
  }

  assert {
    condition     = length(google_secret_manager_secret_iam_member.internal_runner_tls) == 0
    error_message = "Externally managed IAM must not receive an automatic internal TLS grant."
  }
}

run "invalid_endpoint_version" {
  command = plan

  variables {
    internal_runner_endpoint_version = 0
  }

  expect_failures = [var.internal_runner_endpoint_version]
}

run "external_load_balancer_keeps_legacy_ingress" {
  command = plan

  variables {
    loadbalancer_type                  = "external"
    disable_permissive_backend_ingress = false
  }

  assert {
    condition = (
      length(data.google_compute_subnetworks.internal_lb_proxies) == 0 &&
      one(google_compute_firewall.runner_internal_traffic).source_ranges == toset(["0.0.0.0/0"]) &&
      one(google_compute_firewall.proxy_web_traffic).source_ranges == toset(["0.0.0.0/0"]) &&
      toset(one(one(google_compute_firewall.proxy_web_traffic).allow).ports) == toset(["8080", "8443"])
    )
    error_message = "External mode must retain the legacy ingress rules without looking up proxy-only subnets."
  }
}

run "internal_load_balancer_keeps_legacy_ingress_by_default" {
  command = plan

  variables {
    loadbalancer_type       = "internal"
    routable_subnet_name    = "frontend-subnet"
    certificate_secret_id   = "projects/runner-project/secrets/test-cert"
    certificate_secret_read = false
  }

  assert {
    condition = (
      length(data.google_compute_subnetworks.internal_lb_proxies) == 0 &&
      one(google_compute_firewall.runner_internal_traffic).source_ranges == toset(["0.0.0.0/0"]) &&
      one(google_compute_firewall.proxy_web_traffic).source_ranges == toset(["0.0.0.0/0"])
    )
    error_message = "Omitting the opt-in flag must preserve both legacy ingress rules in private mode."
  }
}

run "internal_load_balancer_discovers_proxy_subnet" {
  command = plan

  variables {
    loadbalancer_type                  = "internal"
    routable_subnet_name               = "frontend-subnet"
    certificate_secret_id              = "projects/runner-project/secrets/test-cert"
    certificate_secret_read            = false
    disable_permissive_backend_ingress = true
  }

  override_data {
    target = data.google_compute_subnetworks.internal_lb_proxies[0]
    values = {
      subnetworks = [{
        network       = "https://www.googleapis.com/compute/v1/projects/runner-project/global/networks/runner-vpc"
        ip_cidr_range = "10.20.4.0/26"
      }]
    }
  }

  assert {
    condition = (
      one(data.google_compute_subnetworks.internal_lb_proxies).project == "runner-project" &&
      one(data.google_compute_subnetworks.internal_lb_proxies).region == "us-central1" &&
      one(data.google_compute_subnetworks.internal_lb_proxies).filter == "purpose = REGIONAL_MANAGED_PROXY" &&
      one(google_compute_firewall.proxy_web_traffic).name == "test-runner-proxy-web-traffic" &&
      one(google_compute_firewall.proxy_web_traffic).source_ranges == toset(["10.20.4.0/26"]) &&
      toset(one(one(google_compute_firewall.proxy_web_traffic).allow).ports) == toset(["8443"]) &&
      length(google_compute_firewall.runner_internal_traffic) == 0
    )
    error_message = "The private proxy rule must use the discovered subnet for TCP 8443, without wildcard runner ingress."
  }

  assert {
    condition = (
      one(google_compute_forwarding_rule.https_internal).port_range == "443" &&
      !coalesce(one(google_compute_forwarding_rule.https_internal).allow_global_access, false) &&
      length(google_compute_region_backend_service.proxy_internal) == 1 &&
      length(google_compute_region_instance_group_manager.proxy) == 1 &&
      length(google_compute_firewall.allow_proxy_to_runner_backend) == 1 &&
      length(google_compute_firewall.proxy_health_check) == 1 &&
      contains(google_compute_firewall.runner_health_check.source_ranges, "35.191.0.0/16")
    )
    error_message = "Narrowing ingress must preserve the private load balancer, proxy-to-runner access, and health checks."
  }
}

run "internal_load_balancer_keeps_both_shared_vpc_proxy_subnets" {
  command = plan

  variables {
    loadbalancer_type                  = "internal"
    vpc_project_id                     = "network-host"
    routable_subnet_name               = "frontend-subnet"
    certificate_secret_id              = "projects/runner-project/secrets/test-cert"
    certificate_secret_read            = false
    disable_permissive_backend_ingress = true
  }

  override_data {
    target = data.google_compute_subnetworks.internal_lb_proxies[0]
    values = {
      subnetworks = [
        {
          network       = "https://www.googleapis.com/compute/v1/projects/network-host/global/networks/runner-vpc"
          ip_cidr_range = "10.20.4.0/26"
        },
        {
          network       = "projects/network-host/global/networks/runner-vpc"
          ip_cidr_range = "10.20.5.0/26"
        },
        {
          network       = "https://www.googleapis.com/compute/v1/projects/network-host/global/networks/another-vpc"
          ip_cidr_range = "10.20.6.0/26"
        },
      ]
    }
  }

  assert {
    condition = (
      one(data.google_compute_subnetworks.internal_lb_proxies).project == "network-host" &&
      one(google_compute_firewall.proxy_web_traffic).project == "network-host" &&
      one(google_compute_firewall.proxy_web_traffic).source_ranges == toset(["10.20.4.0/26", "10.20.5.0/26"]) &&
      length(google_compute_firewall.runner_internal_traffic) == 0
    )
    error_message = "The private rule must use both managed proxy ranges in the configured Shared VPC and ignore other networks."
  }
}

run "internal_load_balancer_rejects_missing_proxy_subnet" {
  command = plan

  variables {
    loadbalancer_type                  = "internal"
    routable_subnet_name               = "frontend-subnet"
    certificate_secret_id              = "projects/runner-project/secrets/test-cert"
    certificate_secret_read            = false
    disable_permissive_backend_ingress = true
  }

  override_data {
    target = data.google_compute_subnetworks.internal_lb_proxies[0]
    values = { subnetworks = [] }
  }

  expect_failures = [google_compute_firewall.proxy_web_traffic[0]]
}

run "external_load_balancer_rejects_private_ingress_flag" {
  command = plan

  variables {
    loadbalancer_type                  = "external"
    disable_permissive_backend_ingress = true
  }

  expect_failures = [var.disable_permissive_backend_ingress]
}

run "restricted_runner_rejects_private_ingress_flag" {
  command = plan

  variables {
    loadbalancer_type                  = "internal"
    restrict_ingress                   = true
    disable_permissive_backend_ingress = true
  }

  expect_failures = [var.disable_permissive_backend_ingress]
}
