# Private Foundry Hosted Agents on BYO-AKS

This resource-group template provisions a new Microsoft Foundry account and project on an existing AKS cluster using API `2026-07-15-preview`. Foundry injects agent traffic into your `Microsoft.App/environments` delegated subnet and reaches the cluster's internal `foundry-router`. Clients use the Foundry private endpoint; AKS uses private endpoints for model calls, session snapshots, and image pulls. Foundry, storage, and ACR all have public network access disabled.

The template does not create AKS, publish an agent or image, configure firewalls or NSGs, or provision Application Insights, Foundry IQ, or Cosmos DB. Snapshot storage is for the hosting integration, not the Standard Agent Service's data stores.

## Before deployment

1. Use the same Azure subscription and region for the AKS cluster, Foundry account, storage, and VNets. Check [BYO-AKS prerequisites](https://learn.microsoft.com/azure/foundry/agents/how-to/hosted-agent-own-aks-prerequisites) and provider registration for `Microsoft.App`, `Microsoft.Authorization`, `Microsoft.CognitiveServices`, `Microsoft.ContainerRegistry`, `Microsoft.ContainerService`, `Microsoft.KubernetesConfiguration`, `Microsoft.ManagedIdentity`, `Microsoft.Network`, and `Microsoft.Storage`. The existing AKS Standard cluster needs supported Azure CNI, network policy, OIDC and Workload Identity, and a ready Azure Linux Kata sandbox pool labeled `agents.ai.azure.com/sandbox-node=true`. The root [`provision_aks.sh`](../provision_aks.sh) can prepare the cluster but does not establish this private topology.
2. Check Microsoft's [regional networking limitations](https://learn.microsoft.com/azure/foundry/agents/concepts/hosted-agent-own-aks-feature-availability#regional-networking-limitation). Do not use a region where Foundry-to-AKS traffic falls back to a public load balancer. Follow the [network and firewall rules](https://learn.microsoft.com/azure/foundry/agents/how-to/byo-aks-network-and-firewall-rules): allow TCP 443 from the delegated subnet to the AKS `foundry-router` internal load balancer and recursive DNS for `*.internal.agents.ai.azure.com`. Allow the documented AKS, extension, system image, and Microsoft Entra egress. Private Link for customer resources does not eliminate those platform dependencies.
3. Use an existing target resource group. The deploying principal needs resource and deployment write permissions in that group and permission to assign the roles below at their exact scopes. It also needs `Microsoft.Resources/deployments/*` in the AKS resource group for the scoped RBAC module, VNet and subnet read/join and private DNS link permissions, and peering rights in both VNet scopes for the new-VNet path.

Get the cluster region, node resource group, and kubelet **object ID** (not client ID) with a read-only command:

```bash
az aks show --ids "$AKS_RESOURCE_ID" \
  --query '{id:id,region:location,nodeResourceGroup:nodeResourceGroup,kubeletPrincipalId:identityProfile.kubeletidentity.objectId}' \
  --output json
```

Use the VNet containing the **sandbox node pool**. On a custom VNet, read its subnet ID with `az aks nodepool show --resource-group <aks-rg> --cluster-name <aks-name> --name <sandbox-pool> --query vnetSubnetId`. For the default AKS-managed network, inspect the AKS node resource group and confirm the subnet actually used by the pool.

## Configure and deploy

Copy and edit [`main.bicepparam`](main.bicepparam). Keep `namePrefix` stable (3-9 lowercase letters or digits) for redeployments. Set `location` to the AKS region and use full resource IDs. Names for the account, registry, and storage are generated deterministically; `Standard_ZRS` storage requires regional support.

| Network path | Parameters and prerequisites |
| --- | --- |
| Create and peer a new VNet | Leave `existingNetwork` null and set `aksVnetResourceId`. Set `newVnetAddressPrefix` to an unused RFC 1918 IPv4 `/23` or larger, with no overlap with AKS, its pod/service CIDRs, or networks reachable from it. The template carves out a `/24` for Foundry and a `/27` for endpoints and peers directly with the AKS VNet before onboarding, without gateway transit or forwarded traffic. The AKS VNet must allow the peering write. |
| Reuse an existing VNet | Set `existingNetwork.delegatedSubnetId` and `existingNetwork.peSubnetId` to two subnets in the same VNet. The agent subnet must be a dedicated RFC 1918 IPv4 `/27` or larger, already delegated to `Microsoft.App/environments`. Leave the endpoint subnet undelegated with capacity for all endpoint IPs. This mode does not change the VNet or subnets. If the AKS VNet is different, establish peering and routing first and set `aksVnetResourceId` to link DNS to that VNet as well. |

Avoid `192.168.0.0/24` for endpoint addresses (it overlaps the hosted-agent sandbox network). The template creates and links five zones in the deployment group. If either VNet already links central zones with the same names, adapt the DNS wiring to use those zones before deploying; Azure doesn't allow both links. Peering alone does not propagate DNS. Custom DNS, other client VNets, and on-premises networks need forwarding through a resolver that can resolve the linked Azure private zones.

Leave `model` null to deploy no model. For a qualified EU region such as Sweden Central, the example is `gpt-4.1` version `2025-04-14` with `DataZoneStandard`. Check model availability, version lifetime, and quota before enabling it. `DataZoneStandard` uses the data zone of the deployment region; the SKU alone does not select the EU.

Compile locally first with Azure CLI and Bicep (verified with Bicep `0.49.2`). These commands do not deploy resources or verify preview enrollment or reachability:

```bash
AZURE_CONFIG_DIR="$HOME/.azure-hermes" az bicep build --file infra-private/main.bicep
AZURE_CONFIG_DIR="$HOME/.azure-hermes" az bicep build-params --file infra-private/main.bicepparam --stdout
```

For an approved deployment, use the edited parameter file from the repository root:

```bash
az deployment group create --resource-group "$FOUNDRY_RESOURCE_GROUP" \
  --subscription "$AZURE_SUBSCRIPTION_ID" --parameters infra-private/main.bicepparam
```

ARM sets up networking, the two identities, cluster and storage RBAC, and the Blob endpoint and DNS before creating the Foundry account with `agentHostingConfigurations` and `networkInjections`. It then creates the project, optional model, and a managed-identity connection to the private Premium ACR. RBAC may take time to propagate even after assignments succeed; if onboarding reports a missing grant, confirm scope and allow propagation before retrying with the same parameters. Hosting and agent network injection are creation-time settings; do not expect to retrofit an existing account or switch the cluster, delegated subnet, or hosting identities by changing parameters.

## RBAC and Private Link

| Principal | Exact built-in role | Assignment scope |
| --- | --- | --- |
| Hosting-management UAMI | Reader (`acdd72a7-3385-48ef-bd42-f606fba81ae7`) | Existing AKS cluster |
| Hosting-management UAMI | Kubernetes Extension Contributor (`85cb6faf-e071-4c9b-8136-154b5a04f717`) | Existing AKS cluster |
| Hosting-management UAMI | Managed Identity Federated Identity Credential Contributor (`7e559ce2-48d7-4b27-9128-fa1b247f1308`) | Workload UAMI only |
| Workload UAMI | Storage Blob Data Contributor (`ba92f5b4-2d11-453d-a403-e96b0029c9fe`) | Dedicated snapshot storage account |
| AKS kubelet identity, when supplied | AcrPull (`7f951dda-4ed3-4680-a7ca-43fe172d538d`) | ACR |
| Foundry project system-assigned identity | AcrPull (`7f951dda-4ed3-4680-a7ca-43fe172d538d`) | ACR, for the project connection |

Only the hosting UAMI is attached to the Foundry account alongside its system identity. Foundry manages the workload UAMI's federated credentials; the hosting identity does not receive Blob data access. The workload UAMI does not get AKS management or ACR access. AKS nodes perform image pulls as the kubelet, not as the agent or the snapshot identity. ACR uses registry-level RBAC so that `AcrPull` applies; it has no admin or anonymous pull access and no trusted-service network bypass. Storage uses HTTPS, TLS 1.2 or later, Entra authorization, no public blobs, no shared keys, and no network bypass or hierarchical namespace.

| Private endpoint group ID | Linked private DNS zones |
| --- | --- |
| Foundry `account` | `privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com`, `privatelink.services.ai.azure.com` |
| Storage `blob` | `privatelink.blob.core.windows.net` |
| ACR `registry` | `privatelink.azurecr.io` (registry login and regional data endpoints) |

DNS zone groups manage the endpoint records. From a runner and from AKS, verify that the normal service hostnames resolve to the private endpoint addresses and that HTTPS works. Confirm private endpoint connections are **Approved** and `kubectl -n foundry-system get svc foundry-router` reports an internal address.

## Deploy the sample agent separately

Use the deployment outputs `foundryProjectId`, `foundryProjectEndpoint`, `acrLoginServer`, `registryConnectionId`, and `modelDeploymentName`. The root [`azure.yaml`](../azure.yaml) provisions a different environment and defaults to ACR remote build. Do not run it unmodified against this setup. From a private-network runner, build the image using the sample [`Dockerfile`](../src/agent-framework-agent-basic-responses-byoaks/Dockerfile) and push it with an identity granted **AcrPush** (`8311e382-0749-4cb8-b61a-304f252e45ec`) on this registry. Pair the prebuilt image (prefer a digest) and the `agent-registry` connection with the existing project via the [private ACR deployment flow](https://learn.microsoft.com/azure/foundry/agents/how-to/deploy-hosted-agent-private-azure-container-registry).

Use `PYTHONNOUSERSITE=1` and `AZURE_AI_MODEL_DEPLOYMENT_NAME` for the chosen deployment; the default manifest's `gpt-oss-120b` name does not select the optional GPT-4.1 model. The deploying caller needs Foundry project data-plane permissions. Separately grant the created **agent instance identity** model access, such as **Cognitive Services OpenAI User** (`5e0bd9bd-7b93-4f28-af87-19fc36ad61bd`) on the model-hosting account. Do not use either hosting UAMI for this purpose.
