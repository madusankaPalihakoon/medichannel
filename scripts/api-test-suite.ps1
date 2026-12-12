[CmdletBinding()]
param(
    [string]$BaseUrl = "",
    [string]$AdminEmail = "",
    [string]$AdminPassword = "",
    [string]$TestPassword = "",
    [switch]$AllowWrites,
    [switch]$IncludeDestructive
)

# MediChannel API integration/contract smoke suite.
#
# The suite deliberately uses the public HTTP API only. It creates a uniquely
# named customer first, then logs in and exercises the role-protected APIs.
# Writes are disabled unless -AllowWrites is supplied. DELETE operations are
# skipped unless -IncludeDestructive is also supplied.

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$reportDirectory = Join-Path $repoRoot "tests\api\reports"
New-Item -ItemType Directory -Force -Path $reportDirectory | Out-Null

function Read-DotEnvValue([string]$Name) {
    $envPath = Join-Path $repoRoot ".env"
    if (-not (Test-Path -LiteralPath $envPath)) { return $null }
    $line = Get-Content -LiteralPath $envPath |
        Where-Object { $_ -match "^\s*$([regex]::Escape($Name))\s*=" } |
        Select-Object -First 1
    if (-not $line) { return $null }
    $value = ($line -split "=", 2)[1].Trim()
    if ($value.Length -ge 2 -and
        (($value.StartsWith('"') -and $value.EndsWith('"')) -or
         ($value.StartsWith("'") -and $value.EndsWith("'")))) {
        $value = $value.Substring(1, $value.Length - 2)
    }
    return $value
}

if (-not $BaseUrl) { $BaseUrl = Read-DotEnvValue "BACKEND_API_URL" }
if (-not $BaseUrl) { $BaseUrl = "http://localhost:8080" }
if (-not $AdminEmail) { $AdminEmail = Read-DotEnvValue "INITIAL_ADMIN_EMAIL" }
if (-not $AdminPassword) { $AdminPassword = Read-DotEnvValue "INITIAL_ADMIN_PASSWORD" }
if (-not $TestPassword) { $TestPassword = $env:API_TEST_PASSWORD }
if (-not $TestPassword) { $TestPassword = "ApiTest!2026" }

$BaseUrl = $BaseUrl.TrimEnd('/')
$baseUri = [Uri]$BaseUrl
$runId = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss")
$dataPrefix = "API Test $runId"
$testEmail = "api.test.$($runId.Replace('-', ''))@medichannel.local"
$testNic = "199001$((Get-Random -Minimum 100000 -Maximum 999999))"
$supportsSkipHttpErrorCheck = $PSVersionTable.PSVersion.Major -ge 6

$results = [System.Collections.Generic.List[object]]::new()
$sessions = @{}
$objects = @{}

function ConvertFrom-JsonSafe([string]$Content) {
    if ([string]::IsNullOrWhiteSpace($Content)) { return $null }
    try { return $Content | ConvertFrom-Json -Depth 20 } catch { return $Content }
}

function Get-CookieValue(
    [Microsoft.PowerShell.Commands.WebRequestSession]$Session,
    [string]$Name
) {
    $cookie = $Session.Cookies.GetCookies($baseUri) |
        Where-Object { $_.Name -eq $Name } |
        Select-Object -First 1
    if ($cookie) { return $cookie.Value }
    return $null
}

function Ensure-Csrf([Microsoft.PowerShell.Commands.WebRequestSession]$Session) {
    $token = Get-CookieValue $Session "XSRF-TOKEN"
    if ($token) { return $token }
    Invoke-WebRequest -Uri "$BaseUrl/api/auth/csrf" -Method GET `
        -WebSession $Session -Headers @{ Accept = "application/json" } `
        -UseBasicParsing -ErrorAction Stop | Out-Null
    return Get-CookieValue $Session "XSRF-TOKEN"
}

function Add-Result(
    [string]$Name,
    [string]$Method,
    [string]$Path,
    [string]$Role,
    [string]$Expected,
    [int]$Actual,
    [bool]$Passed,
    [string]$Status,
    [string]$Message,
    [int]$DurationMs
) {
    $results.Add([pscustomobject]@{
        name = $Name
        method = $Method
        path = $Path
        role = $Role
        expectedStatus = $Expected
        actualStatus = $Actual
        passed = $Passed
        status = $Status
        message = $Message
        durationMs = $DurationMs
    })
}

function Invoke-Api {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Path,
        [Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [object]$Body,
        [int[]]$ExpectedStatus = @(200),
        [string]$Role = "anonymous",
        [switch]$WriteOperation,
        [switch]$Destructive,
        [switch]$IncludeCsrf
    )

    if ($WriteOperation -and -not $AllowWrites) {
        Add-Result $Name $Method $Path $Role ($ExpectedStatus -join ",") 0 $true "skipped" "Writes disabled; rerun with -AllowWrites." 0
        return [pscustomobject]@{ Ok = $true; Skipped = $true; Status = 0; Data = $null }
    }
    if ($Destructive -and -not $IncludeDestructive) {
        Add-Result $Name $Method $Path $Role ($ExpectedStatus -join ",") 0 $true "skipped" "Destructive calls disabled; rerun with -IncludeDestructive." 0
        return [pscustomobject]@{ Ok = $true; Skipped = $true; Status = 0; Data = $null }
    }

    $headers = @{ Accept = "application/json" }
    $request = @{
        Uri = "$BaseUrl$Path"
        Method = $Method
        Headers = $headers
        UseBasicParsing = $true
        ErrorAction = "Stop"
    }
    if ($supportsSkipHttpErrorCheck) { $request.SkipHttpErrorCheck = $true }
    if ($Session) {
        $request.WebSession = $Session
        if ($WriteOperation -or $IncludeCsrf) {
            $csrf = Ensure-Csrf $Session
            if ($csrf) { $headers["X-XSRF-TOKEN"] = $csrf }
        }
    }
    if ($null -ne $Body) {
        $request.ContentType = "application/json"
        $request.Body = $Body | ConvertTo-Json -Depth 20 -Compress
    }

    $watch = [Diagnostics.Stopwatch]::StartNew()
    $actual = 0
    $content = ""
    try {
        $response = Invoke-WebRequest @request
        $actual = [int]$response.StatusCode
        $content = [string]$response.Content
    } catch {
        $webResponse = $_.Exception.Response
        if ($webResponse) {
            $actual = [int]$webResponse.StatusCode
            try {
                if ($webResponse.Content) {
                    $content = $webResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                } else {
                    $content = [string]$webResponse.ReasonPhrase
                }
            } catch { $content = $_.Exception.Message }
        } else {
            $content = $_.Exception.Message
        }
    }
    $watch.Stop()
    $data = ConvertFrom-JsonSafe $content
    $passed = $ExpectedStatus -contains $actual
    $message = if ($passed) { "" } else { ($content -replace "\s+", " ").Trim().Substring(0, [Math]::Min(300, ($content -replace "\s+", " ").Trim().Length)) }
    Add-Result $Name $Method $Path $Role ($ExpectedStatus -join ",") $actual $passed ($(if ($passed) { "passed" } else { "failed" })) $message $watch.ElapsedMilliseconds
    return [pscustomobject]@{ Ok = $passed; Skipped = $false; Status = $actual; Data = $data; Raw = $content }
}

function New-Session { return [Microsoft.PowerShell.Commands.WebRequestSession]::new() }

function Login([string]$Role, [string]$Email, [string]$Password) {
    $session = New-Session
    $login = Invoke-Api "Login $Role" "POST" "/api/auth/login" $session `
        @{ email = $Email; password = $Password } @(200) $Role -IncludeCsrf
    if ($login.Ok) { $sessions[$Role] = $session; return $session }
    return $null
}

function Get-Id([object]$Value) {
    if ($null -eq $Value) { return $null }
    if ($Value.id) { return [long]$Value.id }
    if ($Value.user -and $Value.user.id) { return [long]$Value.user.id }
    if ($Value.content -and @($Value.content).Count -gt 0 -and @($Value.content)[0].id) { return [long](@($Value.content)[0].id) }
    if ($Value -is [Array] -and $Value.Count -gt 0 -and $Value[0].id) { return [long]$Value[0].id }
    return $null
}

Write-Host "MediChannel API suite: $BaseUrl"
Write-Host "Run: $runId"
Write-Host "Writes: $AllowWrites | Destructive: $IncludeDestructive"

# Public and infrastructure endpoints.
Invoke-Api "Actuator health" "GET" "/actuator/health" $null $null @(200) "anonymous" | Out-Null
Invoke-Api "CSRF bootstrap" "GET" "/api/auth/csrf" (New-Session) $null @(204) "anonymous" | Out-Null
$notices = Invoke-Api "Public notices" "GET" "/api/notices" $null $null @(200) "anonymous"
$doctorsPublic = Invoke-Api "Public doctors" "GET" "/api/doctors/public" $null $null @(200) "anonymous"
Invoke-Api "Public doctor search" "GET" "/api/doctors/public/search?name=doctor" $null $null @(200) "anonymous" | Out-Null
Invoke-Api "Active doctors" "GET" "/api/doctors/active" $null $null @(200) "anonymous" | Out-Null
Invoke-Api "Doctor keyword search" "GET" "/api/doctors/search?keyword=doctor" $null $null @(200) "anonymous" | Out-Null
$specialisations = Invoke-Api "Public specialisations" "GET" "/api/specialisations" $null $null @(200) "anonymous"
Invoke-Api "Specialisation search" "GET" "/api/specialisations/search?name=medicine" $null $null @(200) "anonymous" | Out-Null
$sessionsPublic = Invoke-Api "Public sessions" "GET" "/api/sessions" $null $null @(200) "anonymous"
Invoke-Api "Rooms unauthenticated" "GET" "/api/rooms" $null $null @(401, 403) "anonymous" | Out-Null

# The requested first write: create a fresh customer through the API, never SQL.
$customerSession = New-Session
$registration = Invoke-Api "Register generated customer" "POST" "/api/auth/register" $customerSession `
    @{
        fullName = "$dataPrefix Customer"
        nic = $testNic
        dateOfBirth = "1990-01-01"
        gender = "Other"
        phone = "07$((Get-Random -Minimum 10000000 -Maximum 99999999))"
        email = $testEmail
        address = "API test data; safe to remove by email: $testEmail"
        timeZone = "Asia/Colombo"
        password = $TestPassword
    } @(201) "CUSTOMER" -WriteOperation
if ($registration.Ok -and -not $registration.Skipped) { $sessions["CUSTOMER"] = $customerSession; $objects.customer = $registration.Data.user }

if ($sessions.ContainsKey("CUSTOMER")) {
    $customer = $sessions["CUSTOMER"]
    Invoke-Api "Customer current user" "GET" "/api/auth/me" $customer $null @(200) "CUSTOMER" | Out-Null
    Invoke-Api "Customer websocket token" "GET" "/api/auth/websocket-token" $customer $null @(200) "CUSTOMER" | Out-Null
    $customerProfile = Invoke-Api "Customer patient profile" "GET" "/api/patients/me" $customer $null @(200) "CUSTOMER"
    if ($customerProfile.Ok -and $customerProfile.Data.id) { $objects.patientId = [long]$customerProfile.Data.id }
    Invoke-Api "Update customer profile" "PUT" "/api/patients/me" $customer `
        @{ phone = "0712345678"; address = "Updated by API suite"; timeZone = "Asia/Colombo" } @(200) "CUSTOMER" -WriteOperation | Out-Null
    Invoke-Api "Customer appointments" "GET" "/api/appointments/mine" $customer $null @(200) "CUSTOMER" | Out-Null
    Invoke-Api "Customer feedback" "GET" "/api/feedback/mine" $customer $null @(200) "CUSTOMER" | Out-Null
    Invoke-Api "Customer notifications" "GET" "/api/notifications/mine" $customer $null @(200) "CUSTOMER" | Out-Null
    Invoke-Api "Customer cannot access admin" "GET" "/api/admin/users" $customer $null @(403) "CUSTOMER" | Out-Null
    Invoke-Api "Customer cannot access manager" "GET" "/api/manager/overview" $customer $null @(403) "CUSTOMER" | Out-Null
}

# Admin and role fixtures are created only when explicitly enabled.
if ($AdminEmail -and $AdminPassword) {
    $admin = Login "ADMIN" $AdminEmail $AdminPassword
    if ($admin) {
        Invoke-Api "Admin current user" "GET" "/api/auth/me" $admin $null @(200) "ADMIN" | Out-Null
        $adminUsers = Invoke-Api "Admin user list" "GET" "/api/admin/users?page=0&size=100" $admin $null @(200) "ADMIN"
        Invoke-Api "Admin audit logs" "GET" "/api/admin/audit-logs?page=0&size=25" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin doctors" "GET" "/api/doctors" $admin $null @(200) "ADMIN" | Out-Null
        $rooms = Invoke-Api "Admin rooms" "GET" "/api/rooms" $admin $null @(200) "ADMIN"
        Invoke-Api "Admin sessions" "GET" "/api/sessions" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin appointments" "GET" "/api/appointments" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin payments" "GET" "/api/payments" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin payment revenue total" "GET" "/api/payments/revenue/total" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin payment revenue" "GET" "/api/payments/revenue?startDate=2026-01-01T00:00:00Z&endDate=2026-12-31T23:59:59Z" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin payment report" "GET" "/api/payments/report?startDate=2026-01-01T00:00:00Z&endDate=2026-12-31T23:59:59Z" $admin $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Admin cannot access cashier" "GET" "/api/cashier/payments" $admin $null @(403) "ADMIN" | Out-Null

        if ($AllowWrites) {
            $specialisationId = $null
            if ($specialisations.Data) { $specialisationId = @($specialisations.Data)[0].id }
            if (-not $specialisationId) {
                $createdSpecialisation = Invoke-Api "Create API test specialisation" "POST" "/api/specialisations" $admin `
                    @{ name = "$dataPrefix Specialisation"; description = "Generated by the API test suite" } @(201) "ADMIN" -WriteOperation
                if ($createdSpecialisation.Ok) { $specialisationId = $createdSpecialisation.Data.id }
            }
            if ($specialisationId) { $objects.specialisationId = [long]$specialisationId }

            $roomId = $null
            # Always use a unique room. Reusing the first room can conflict
            # with a session left by an earlier integration-test run.
            $createdRoom = Invoke-Api "Create API test room" "POST" "/api/rooms" $admin `
                @{ roomName = "$dataPrefix Room"; location = "API test environment"; active = $true } @(201) "ADMIN" -WriteOperation
            if ($createdRoom.Ok) { $roomId = $createdRoom.Data.id }
            if (-not $roomId -and $rooms.Data) { $roomId = @($rooms.Data)[0].id }

            $staff = @(
                @{ role = "MANAGER"; email = "api.$($runId.Replace('-', ''))@manager.medichannel.local"; name = "$dataPrefix Manager" },
                @{ role = "CASHIER"; email = "api.$($runId.Replace('-', ''))@cashier.medichannel.local"; name = "$dataPrefix Cashier" },
                @{ role = "PHARMACY"; email = "api.$($runId.Replace('-', ''))@pharmacy.medichannel.local"; name = "$dataPrefix Pharmacy" },
                @{ role = "DOCTOR"; email = "api.$($runId.Replace('-', ''))@doctor.medichannel.local"; name = "Dr. $dataPrefix Doctor" }
            )
            foreach ($account in $staff) {
                $created = Invoke-Api "Create $($account.role) test account" "POST" "/api/admin/users" $admin `
                    @{ fullName = $account.name; email = $account.email; temporaryPassword = $TestPassword; role = $account.role } @(201) "ADMIN" -WriteOperation
                if ($created.Ok) { $objects[$account.role] = $created.Data }
                Login $account.role $account.email $TestPassword | Out-Null
            }

            # Create one future, open session and one appointment so queue,
            # appointment and consultation reads have real dependent IDs.
            $doctorRows = Invoke-Api "Find API test doctor profile" "GET" "/api/doctors" $admin $null @(200) "ADMIN"
            $doctorId = $null
            if ($objects.DOCTOR -and $doctorRows.Data) {
                $doctorId = @($doctorRows.Data) |
                    Where-Object { $_.userId -eq $objects.DOCTOR.id } |
                    Select-Object -ExpandProperty id -First 1
            }
            if (-not $doctorId -and $doctorRows.Data) { $doctorId = @($doctorRows.Data)[0].id }
            if ($doctorId -and $specialisationId -and $roomId) {
                $futureDate = (Get-Date).Date.AddDays(2).ToString("yyyy-MM-dd")
                $objects.doctorId = [long]$doctorId
                $objects.roomId = [long]$roomId
                Invoke-Api "Session availability" "GET" "/api/sessions/availability?doctorId=$doctorId&roomId=$roomId&sessionDate=$futureDate&startTime=09:00&endTime=12:00&sessionType=PHYSICAL" $null $null @(200) "anonymous" | Out-Null
                $createdSession = Invoke-Api "Create API test session" "POST" "/api/sessions" $admin `
                    @{ doctorId = [long]$doctorId; roomId = [long]$roomId; sessionDate = $futureDate; startTime = "09:00"; endTime = "12:00"; sessionType = "PHYSICAL"; maxPatients = 10; minutesPerPatient = 15; consultationFee = 1500.00 } @(201) "ADMIN" -WriteOperation
                if ($createdSession.Ok) {
                    $objects.session = $createdSession.Data
                    $sessionId = $createdSession.Data.id
                    Invoke-Api "Open API test session" "PATCH" "/api/sessions/$sessionId/open" $admin $null @(200) "ADMIN" -WriteOperation | Out-Null
                    if ($objects.patientId) {
                        $createdAppointment = Invoke-Api "Create API test appointment" "POST" "/api/appointments" $sessions["CUSTOMER"] `
                            @{ sessionId = [long]$sessionId; patientId = [long]$objects.patientId; reasonForVisit = "Automated API integration test" } @(201) "CUSTOMER" -WriteOperation
                        if ($createdAppointment.Ok) { $objects.appointment = $createdAppointment.Data }
                    }
                }
            }
        }
    }
}

# Role-specific read coverage. These calls prove authorization and response
# contracts even when the database has no appointment/session fixtures.
if ($sessions.ContainsKey("MANAGER")) {
    $manager = $sessions["MANAGER"]
    Invoke-Api "Manager overview" "GET" "/api/manager/overview" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager payments" "GET" "/api/manager/payments" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager payments page" "GET" "/api/manager/payments/page?page=0&size=25" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager notices" "GET" "/api/manager/notices" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager notices page" "GET" "/api/manager/notices/page?page=0&size=25" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager feedback" "GET" "/api/manager/feedback" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager feedback page" "GET" "/api/manager/feedback/page?page=0&size=25" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager patients" "GET" "/api/manager/patients" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager patients page" "GET" "/api/manager/patients/page?page=0&size=25" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager appointments" "GET" "/api/manager/appointments?date=2026-12-12" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager appointments page" "GET" "/api/manager/appointments/page?date=2026-12-12&page=0&size=25" $manager $null @(200) "MANAGER" | Out-Null
    Invoke-Api "Manager reports" "GET" "/api/manager/reports" $manager $null @(200) "MANAGER" | Out-Null
}

if ($sessions.ContainsKey("DOCTOR")) {
    $doctor = $sessions["DOCTOR"]
    Invoke-Api "Doctor overview" "GET" "/api/doctor/overview" $doctor $null @(200) "DOCTOR" | Out-Null
    Invoke-Api "Doctor sessions" "GET" "/api/doctor/sessions" $doctor $null @(200) "DOCTOR" | Out-Null
    Invoke-Api "Doctor patients" "GET" "/api/doctor/patients" $doctor $null @(200) "DOCTOR" | Out-Null
}

if ($sessions.ContainsKey("CASHIER")) {
    $cashier = $sessions["CASHIER"]
    Invoke-Api "Cashier payments" "GET" "/api/cashier/payments" $cashier $null @(200) "CASHIER" | Out-Null
    Invoke-Api "Cashier balance" "GET" "/api/cashier/balance" $cashier $null @(200) "CASHIER" | Out-Null
    Invoke-Api "Cashier cannot access admin" "GET" "/api/admin/users" $cashier $null @(403) "CASHIER" | Out-Null
}

if ($sessions.ContainsKey("PHARMACY")) {
    $pharmacy = $sessions["PHARMACY"]
    Invoke-Api "Pharmacy prescriptions" "GET" "/api/pharmacy/prescriptions" $pharmacy $null @(200) "PHARMACY" | Out-Null
    Invoke-Api "Pharmacy cannot access admin" "GET" "/api/admin/users" $pharmacy $null @(403) "PHARMACY" | Out-Null
}

# Dependent-resource coverage created by the write-enabled fixture phase.
if ($objects.specialisationId) {
    Invoke-Api "Specialisation by ID" "GET" "/api/specialisations/$($objects.specialisationId)" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Specialisation search by name" "GET" "/api/specialisations/search?name=API" $null $null @(200) "anonymous" | Out-Null
}
if ($objects.doctorId) {
    Invoke-Api "Doctor by ID" "GET" "/api/doctors/$($objects.doctorId)" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Doctor fee" "GET" "/api/doctors/$($objects.doctorId)/fee" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Doctor qualifications" "GET" "/api/doctors/$($objects.doctorId)/qualifications" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Doctors by specialisation" "GET" "/api/doctors/specialisation/$($objects.specialisationId)" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Doctor search by keyword" "GET" "/api/doctors/search?keyword=API" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Public doctor search with fixture" "GET" "/api/doctors/public/search?name=API" $null $null @(200) "anonymous" | Out-Null
}
if ($objects.session) {
    $fixtureSessionId = [long]$objects.session.id
    Invoke-Api "Session by ID" "GET" "/api/sessions/$fixtureSessionId" $null $null @(200) "anonymous" | Out-Null
    Invoke-Api "Session queue as doctor" "GET" "/api/queue/sessions/$fixtureSessionId" $sessions["DOCTOR"] $null @(200) "DOCTOR" | Out-Null
    if ($sessions.ContainsKey("CUSTOMER")) {
        Invoke-Api "Customer queue entry" "GET" "/api/queue/sessions/$fixtureSessionId/mine" $sessions["CUSTOMER"] $null @(200) "CUSTOMER" | Out-Null
    }
}
if ($objects.appointment) {
    $fixtureAppointmentId = [long]$objects.appointment.id
    Invoke-Api "Appointment by ID" "GET" "/api/appointments/$fixtureAppointmentId" $sessions["CUSTOMER"] $null @(200) "CUSTOMER" | Out-Null
    Invoke-Api "Appointments by session" "GET" "/api/appointments/session/$($objects.session.id)" $sessions["DOCTOR"] $null @(200) "DOCTOR" | Out-Null
    Invoke-Api "Appointments by patient" "GET" "/api/appointments/patient/$($objects.patientId)" $sessions["CUSTOMER"] $null @(200) "CUSTOMER" | Out-Null
    if ($sessions.ContainsKey("CASHIER")) {
        $createdPayment = Invoke-Api "Create API test payment" "POST" "/api/cashier/payments" $sessions["CASHIER"] `
            @{ appointmentId = $fixtureAppointmentId; amount = 1500.00; paymentMethod = "CASH"; paymentStatus = "PAID" } @(200) "CASHIER" -WriteOperation
        if ($createdPayment.Ok -and $createdPayment.Data.id) {
            $objects.payment = $createdPayment.Data
            Invoke-Api "Update API test payment" "PUT" "/api/cashier/payments/$($createdPayment.Data.id)" $sessions["CASHIER"] `
                @{ appointmentId = $fixtureAppointmentId; amount = 1500.00; paymentMethod = "CASH"; paymentStatus = "PAID" } @(200) "CASHIER" -WriteOperation | Out-Null
        }
        Invoke-Api "Mark test appointment arrived" "PATCH" "/api/queue/appointments/$fixtureAppointmentId/arrive" $sessions["CASHIER"] $null @(200) "CASHIER" -WriteOperation | Out-Null
        Invoke-Api "Cashier queue session" "GET" "/api/queue/sessions/$($objects.session.id)" $sessions["CASHIER"] $null @(200) "CASHIER" | Out-Null
        Invoke-Api "Mark test appointment no-show" "PATCH" "/api/queue/appointments/$fixtureAppointmentId/no-show" $sessions["CASHIER"] $null @(200) "CASHIER" -WriteOperation | Out-Null
    }
    if ($objects.payment -and $sessions.ContainsKey("ADMIN")) {
        Invoke-Api "Payment by ID" "GET" "/api/payments/$($objects.payment.id)" $sessions["ADMIN"] $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Payment by appointment" "GET" "/api/payments/appointment/$fixtureAppointmentId" $sessions["ADMIN"] $null @(200) "ADMIN" | Out-Null
        Invoke-Api "Payments by status" "GET" "/api/payments/status/PAID" $sessions["ADMIN"] $null @(200) "ADMIN" | Out-Null
    }
}

# Route-level inventory. This is saved with the report so skipped dependent
# routes are visible rather than being mistaken for tested endpoints.
$routeInventory = @(
    "POST /api/auth/register", "POST /api/auth/login", "POST /api/auth/logout", "GET /api/auth/me", "GET /api/auth/websocket-token", "POST /api/auth/change-password",
    "POST /api/appointments", "GET /api/appointments", "GET /api/appointments/mine", "GET /api/appointments/{id}", "GET /api/appointments/session/{sessionId}", "GET /api/appointments/patient/{patientId}", "PATCH /api/appointments/{id}/cancel", "PATCH /api/appointments/{id}/status",
    "GET /api/cashier/payments", "POST /api/cashier/payments", "PUT /api/cashier/payments/{id}", "GET /api/cashier/balance",
    "GET /api/doctors", "GET /api/doctors/search", "GET /api/doctors/specialisation/{id}", "GET /api/doctors/active", "GET /api/doctors/public", "GET /api/doctors/public/search", "GET /api/doctors/{id}", "POST /api/doctors", "PUT /api/doctors/{id}", "PATCH /api/doctors/{id}/deactivate", "PATCH /api/doctors/{id}/active", "GET /api/doctors/{id}/fee", "PUT /api/doctors/{id}/fee", "GET /api/doctors/{id}/qualifications", "PUT /api/doctors/{id}/qualifications",
    "GET /api/doctor/overview", "GET /api/doctor/sessions", "GET /api/doctor/patients", "PATCH /api/doctor/appointments/{id}/status", "GET /api/doctor/appointments/{id}/consultation", "PUT /api/doctor/appointments/{id}/consultation", "POST /api/doctor/appointments/{id}/consultation/open", "GET /api/doctor/consultations/{id}/messages", "POST /api/doctor/consultations/{id}/messages",
    "POST /api/consultations/appointment/{appointmentId}/open", "PUT /api/consultations/appointment/{appointmentId}", "GET /api/consultations/appointment/{appointmentId}", "GET /api/consultations/{id}/messages", "POST /api/consultations/{id}/messages",
    "GET /api/rooms", "GET /api/rooms/active", "POST /api/rooms", "PUT /api/rooms/{id}", "PATCH /api/rooms/{id}/active",
    "GET /api/notices", "POST /api/local-fixtures/sessions", "POST /api/local-fixtures/appointments",
    "POST /api/queue/sessions/{sessionId}/next", "PATCH /api/queue/appointments/{id}/arrive", "PATCH /api/queue/appointments/{id}/complete", "PATCH /api/queue/appointments/{id}/no-show", "GET /api/queue/sessions/{id}", "GET /api/queue/sessions/{id}/mine",
    "POST /api/specialisations", "PUT /api/specialisations/{id}", "PATCH /api/specialisations/{id}/active", "GET /api/specialisations", "GET /api/specialisations/{id}", "GET /api/specialisations/search",
    "POST /api/admin/users", "GET /api/admin/users", "PATCH /api/admin/users/{id}/active", "POST /api/admin/users/{id}/reset-password", "GET /api/admin/audit-logs",
    "POST /api/payments", "GET /api/payments/{id}", "GET /api/payments", "GET /api/payments/appointment/{id}", "PATCH /api/payments/{id}/status", "GET /api/payments/status/{status}", "GET /api/payments/revenue/total", "GET /api/payments/revenue", "GET /api/payments/report",
    "GET /api/pharmacy/prescriptions", "PATCH /api/pharmacy/prescriptions/{id}/dispense",
    "GET /api/manager/overview", "GET /api/manager/payments", "GET /api/manager/payments/page", "POST /api/manager/payments", "PUT /api/manager/payments/{id}", "GET /api/manager/notices", "GET /api/manager/notices/page", "POST /api/manager/notices", "PUT /api/manager/notices/{id}", "DELETE /api/manager/notices/{id}", "GET /api/manager/feedback", "GET /api/manager/feedback/page", "PATCH /api/manager/feedback/{id}", "DELETE /api/manager/feedback/{id}", "GET /api/manager/patients", "GET /api/manager/patients/page", "GET /api/manager/appointments", "GET /api/manager/appointments/page", "PATCH /api/manager/appointments/{id}/status", "GET /api/manager/reports",
    "GET /api/notifications/mine", "PATCH /api/notifications/{id}/read", "GET /api/patients/me", "PUT /api/patients/me", "GET /api/sessions", "GET /api/sessions/{id}", "POST /api/sessions", "PUT /api/sessions/{id}", "PATCH /api/sessions/{id}/open", "PATCH /api/sessions/{id}/close", "PATCH /api/sessions/{id}/start", "PATCH /api/sessions/{id}/next", "PATCH /api/sessions/{id}/delay", "PATCH /api/sessions/{id}/cancel", "GET /api/sessions/availability", "GET /api/feedback/mine", "POST /api/feedback/appointments/{id}"
)

$testedPaths = @($results | Where-Object { $_.status -ne "skipped" } | ForEach-Object { "$($_.method) $($_.path)" })
$testedResults = @($results | Where-Object { $_.status -ne "skipped" })
function Test-RouteTemplate([string]$Template, [object]$Result) {
    $parts = $Template -split " ", 2
    if ($parts.Count -ne 2 -or $Result.method -ne $parts[0]) { return $false }
    $pattern = [regex]::Escape($parts[1])
    $pattern = [regex]::Replace($pattern, "\\\{[^}]+}", "[^/?]+")
    return $Result.path -match "^$pattern(?:\?.*)?$"
}
$inventory = @($routeInventory | ForEach-Object {
    $routeTemplate = $_
    $matched = @($testedResults | Where-Object { Test-RouteTemplate $routeTemplate $_ })
    [pscustomobject]@{ route = $routeTemplate; tested = ($matched.Count -gt 0); note = if ($matched.Count -gt 0) { "executed" } else { "requires a dependent fixture or role-specific write" } }
})

$report = [pscustomobject]@{
    application = "MediChannel"
    baseUrl = $BaseUrl
    runId = $runId
    startedAtUtc = (Get-Date).ToUniversalTime().ToString("o")
    writesEnabled = [bool]$AllowWrites
    destructiveEnabled = [bool]$IncludeDestructive
    generatedCustomer = [pscustomobject]@{ email = $testEmail; nic = $testNic; passwordSavedSeparately = $true }
    summary = [pscustomobject]@{
        total = $results.Count
        passed = @($results | Where-Object { $_.status -eq "passed" }).Count
        failed = @($results | Where-Object { $_.status -eq "failed" }).Count
        skipped = @($results | Where-Object { $_.status -eq "skipped" }).Count
        routesInInventory = $routeInventory.Count
        routesExecuted = @($inventory | Where-Object tested).Count
    }
    results = @($results)
    routeInventory = $inventory
}

$reportPath = Join-Path $reportDirectory "api-test-$runId.json"
$latestPath = Join-Path $reportDirectory "latest.json"
$credentialsPath = Join-Path $reportDirectory "credentials-$runId.json"
$report | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $reportPath -Encoding UTF8
$report | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $latestPath -Encoding UTF8
[pscustomobject]@{ email = $testEmail; password = $TestPassword; adminEmailProvided = [bool]$AdminEmail } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $credentialsPath -Encoding UTF8

Write-Host ""
Write-Host "API suite complete: passed=$($report.summary.passed), failed=$($report.summary.failed), skipped=$($report.summary.skipped)"
Write-Host "Executed routes: $($report.summary.routesExecuted)/$($report.summary.routesInInventory)"
Write-Host "Report: $reportPath"
Write-Host "Credentials (gitignored): $credentialsPath"
if ($report.summary.failed -gt 0) { exit 1 }
