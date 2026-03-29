<#
.SYNOPSIS
    Single-click deployment of AI Research Paper Digest to Azure.

.DESCRIPTION
    Creates all Azure resources (Resource Group, PostgreSQL, Storage, Azure OpenAI,
    Container Registry, App Service) builds and deploys the Docker container, and
    configures all environment variables.

.PARAMETER Location
    Azure region. Default: eastus2

.PARAMETER ResourceGroup
    Resource group name. Default: rg-paper-digest

.PARAMETER Prefix
    Naming prefix for all resources. Default: paperdigest

.EXAMPLE
    .\deploy.ps1
    .\deploy.ps1 -Location westus3 -Prefix mydigest
#>
param(
    [string]$Location        = "eastus2",
    [string]$ResourceGroup   = "rg-paper-digest",
    [string]$Prefix          = "paperdigest",
    [string]$OpenAIModel     = "gpt-4o",
    [string]$OpenAIVersion   = "2024-08-06",
    [int]$OpenAICapacity     = 10
)

$ErrorActionPreference = "Stop"

# ---------- Derived names ----------
$PostgresServer  = "$Prefix-db"
$PostgresUser    = "pgadmin"
$PostgresDb      = "paper_digest"
$StorageAccount  = "${Prefix}stor".ToLower() -replace '[^a-z0-9]', ''
$AcrName         = "${Prefix}acr".ToLower() -replace '[^a-z0-9]', ''
$AppPlan         = "$Prefix-plan"
$WebApp          = "$Prefix-app"
$OpenAIName      = "$Prefix-ai"
$DeploymentName  = $OpenAIModel
$BlobContainer   = "paper-pdfs"
$ImageTag        = "${AcrName}.azurecr.io/paper-digest:latest"

# ---------- Generate secure password ----------
$PostgresPassword = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 24 | ForEach-Object { [char]$_ })
$PostgresPassword += "Aa1!"  # Ensure complexity requirements

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host " AI Research Paper Digest — Azure Deploy" -ForegroundColor Cyan
Write-Host "========================================`n" -ForegroundColor Cyan

# ---------- 1. Resource Group ----------
Write-Host "[1/9] Creating resource group $ResourceGroup..." -ForegroundColor Yellow
az group create --name $ResourceGroup --location $Location --output none

# ---------- 2. PostgreSQL Flexible Server ----------
Write-Host "[2/9] Creating PostgreSQL Flexible Server..." -ForegroundColor Yellow
az postgres flexible-server create `
    --resource-group $ResourceGroup `
    --name $PostgresServer `
    --location $Location `
    --admin-user $PostgresUser `
    --admin-password $PostgresPassword `
    --sku-name Standard_B1ms `
    --tier Burstable `
    --storage-size 32 `
    --version 16 `
    --yes `
    --output none

# Allow Azure services
az postgres flexible-server firewall-rule create `
    --resource-group $ResourceGroup `
    --name $PostgresServer `
    --rule-name AllowAzure `
    --start-ip-address 0.0.0.0 `
    --end-ip-address 0.0.0.0 `
    --output none

# Create database
az postgres flexible-server db create `
    --resource-group $ResourceGroup `
    --server-name $PostgresServer `
    --database-name $PostgresDb `
    --output none

Write-Host "  PostgreSQL: $PostgresServer.postgres.database.azure.com" -ForegroundColor DarkGray

# ---------- 3. Storage Account ----------
Write-Host "[3/9] Creating Storage Account..." -ForegroundColor Yellow
az storage account create `
    --resource-group $ResourceGroup `
    --name $StorageAccount `
    --location $Location `
    --sku Standard_LRS `
    --output none

$StorageConnectionString = (az storage account show-connection-string `
    --resource-group $ResourceGroup `
    --name $StorageAccount `
    --output tsv)

az storage container create `
    --name $BlobContainer `
    --connection-string $StorageConnectionString `
    --output none

# ---------- 4. Azure OpenAI (AI Foundry) ----------
Write-Host "[4/9] Creating Azure OpenAI resource..." -ForegroundColor Yellow
az cognitiveservices account create `
    --resource-group $ResourceGroup `
    --name $OpenAIName `
    --location $Location `
    --kind OpenAI `
    --sku S0 `
    --output none

# Deploy model
Write-Host "  Deploying model $OpenAIModel..." -ForegroundColor DarkGray
az cognitiveservices account deployment create `
    --resource-group $ResourceGroup `
    --name $OpenAIName `
    --deployment-name $DeploymentName `
    --model-name $OpenAIModel `
    --model-version $OpenAIVersion `
    --model-format OpenAI `
    --sku-capacity $OpenAICapacity `
    --sku-name Standard `
    --output none

$OpenAIEndpoint = (az cognitiveservices account show `
    --resource-group $ResourceGroup `
    --name $OpenAIName `
    --query "properties.endpoint" --output tsv)

$OpenAIKey = (az cognitiveservices account keys list `
    --resource-group $ResourceGroup `
    --name $OpenAIName `
    --query "key1" --output tsv)

Write-Host "  Endpoint: $OpenAIEndpoint" -ForegroundColor DarkGray

# ---------- 5. Container Registry ----------
Write-Host "[5/9] Creating Container Registry..." -ForegroundColor Yellow
az acr create `
    --resource-group $ResourceGroup `
    --name $AcrName `
    --sku Basic `
    --admin-enabled true `
    --output none

# ---------- 6. Build Docker image ----------
Write-Host "[6/9] Building Docker image in ACR..." -ForegroundColor Yellow
az acr build `
    --registry $AcrName `
    --image paper-digest:latest `
    --file Dockerfile . `
    --output none

# ---------- 7. App Service Plan + Web App ----------
Write-Host "[7/9] Creating App Service..." -ForegroundColor Yellow
az appservice plan create `
    --resource-group $ResourceGroup `
    --name $AppPlan `
    --location $Location `
    --is-linux `
    --sku B1 `
    --output none

$AcrPassword = (az acr credential show --name $AcrName --query "passwords[0].value" --output tsv)

az webapp create `
    --resource-group $ResourceGroup `
    --plan $AppPlan `
    --name $WebApp `
    --deployment-container-image-name $ImageTag `
    --docker-registry-server-url "https://${AcrName}.azurecr.io" `
    --docker-registry-server-user $AcrName `
    --docker-registry-server-password $AcrPassword `
    --output none

# ---------- 8. Configure App Settings ----------
Write-Host "[8/9] Configuring environment variables..." -ForegroundColor Yellow
$DatabaseUrl = "postgresql+asyncpg://${PostgresUser}:${PostgresPassword}@${PostgresServer}.postgres.database.azure.com:5432/${PostgresDb}?ssl=require"

az webapp config appsettings set `
    --resource-group $ResourceGroup `
    --name $WebApp `
    --settings `
        AZURE_OPENAI_ENDPOINT=$OpenAIEndpoint `
        AZURE_OPENAI_API_KEY=$OpenAIKey `
        AZURE_OPENAI_DEPLOYMENT=$DeploymentName `
        DATABASE_URL=$DatabaseUrl `
        AZURE_BLOB_CONNECTION_STRING=$StorageConnectionString `
        AZURE_BLOB_CONTAINER_NAME=$BlobContainer `
        WEBSITES_PORT=8000 `
    --output none

# Always On
az webapp config set `
    --resource-group $ResourceGroup `
    --name $WebApp `
    --always-on true `
    --output none

# ---------- 9. Restart ----------
Write-Host "[9/9] Starting application..." -ForegroundColor Yellow
az webapp restart `
    --resource-group $ResourceGroup `
    --name $WebApp `
    --output none

# ---------- Done ----------
$AppUrl = "https://${WebApp}.azurewebsites.net"

Write-Host "`n========================================" -ForegroundColor Green
Write-Host " Deployment Complete!" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green
Write-Host ""
Write-Host "  App URL:        $AppUrl/ui" -ForegroundColor White
Write-Host "  API URL:        $AppUrl/docs" -ForegroundColor White
Write-Host "  OpenAI:         $OpenAIEndpoint" -ForegroundColor DarkGray
Write-Host "  PostgreSQL:     $PostgresServer.postgres.database.azure.com" -ForegroundColor DarkGray
Write-Host "  Resource Group: $ResourceGroup" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  The app may take 1-2 minutes to start up." -ForegroundColor Yellow
Write-Host "  The scheduler will poll arXiv feeds every $($settings.poll_interval_hours ?? 6) hours." -ForegroundColor Yellow
Write-Host ""
Write-Host "To tear down all resources:" -ForegroundColor DarkGray
Write-Host "  az group delete --name $ResourceGroup --yes --no-wait" -ForegroundColor DarkGray
Write-Host ""

# Open in browser
Start-Process $AppUrl/ui
