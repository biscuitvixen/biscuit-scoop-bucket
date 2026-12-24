<#
.SYNOPSIS
    Prints the names of the files inside a remote zip, reading only the
    end of the archive.

.DESCRIPTION
    Some vendors publish a zip at a fixed URL and replace it on each
    release, so the URL carries no version but the files inside are
    named after it. A zip lists its files in a central directory near
    the end of the archive, and the end-of-central-directory record
    that closes the file says where that directory starts. This script
    fetches the tail with an HTTP range request, finds the end record,
    and reads the names from the central directory, so a check costs a
    few kilobytes rather than the whole download.

    Manifests call it relative to their own path, which checkver exposes
    as $file, and match the version out of the printed names:

        "checkver": {
            "script": "& \"$(Split-Path $file)\\..\\scripts\\zip-entry-names.ps1\" -Url 'https://example.com/app.zip'",
            "regex": "Setup_([\\d.]+)\\.exe"
        }

    The server must honour range requests; one that answers with the
    whole file is treated as an error rather than downloaded. Some hosts
    do so only now and then, so a failed read is tried twice more, after
    5 and then 15 seconds, before the script gives up. Zip64
    archives, which only arise past 4 GiB or 65,535 entries, are not
    supported. Names are decoded as UTF-8, so a legacy CP437 name
    outside ASCII comes out mangled; version numbers are unaffected.

.PARAMETER Url
    URL of the zip.
#>
param(
    [Parameter(Mandatory = $true)]
    [string] $Url
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

# The end record is 22 bytes followed by a comment of up to 65,535
$END_RECORD_MAX_SIZE = 22 + 65535
$END_RECORD_SIGNATURE = 0x06054b50
$ENTRY_SIGNATURE = 0x02014b50

# Seconds to wait before each retry; one attempt more than there are delays
$RETRY_DELAYS = 5, 15

$client = [System.Net.Http.HttpClient]::new()
$client.DefaultRequestHeaders.UserAgent.ParseAdd('scoop-checkver')

# Fetch a byte range, refusing a server that ignores the range.
# A null $From with a $To of N asks for the last N bytes.
function Get-ByteRange([Nullable[long]] $From, [Nullable[long]] $To) {
    $request = [System.Net.Http.HttpRequestMessage]::new('GET', $Url)
    $request.Headers.Range = [System.Net.Http.Headers.RangeHeaderValue]::new($From, $To)
    $response = $client.SendAsync(
        $request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
    ).GetAwaiter().GetResult()
    if ($response.StatusCode -ne [System.Net.HttpStatusCode]::PartialContent) {
        # Drop the connection, or the unread body holds it open into a retry
        $response.Dispose()
        throw "$Url answered $([int]$response.StatusCode) to a range request, not 206"
    }
    [pscustomobject]@{
        Bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        Start = $response.Content.Headers.ContentRange.From
    }
}

# Read the names in one pass over the archive
function Get-EntryNames {
    # Find the end record by scanning back from the last place it can start
    $tail = Get-ByteRange $null $END_RECORD_MAX_SIZE
    $bytes = $tail.Bytes
    $end = -1
    for ($i = $bytes.Length - 22; $i -ge 0; $i--) {
        if ([BitConverter]::ToUInt32($bytes, $i) -eq $END_RECORD_SIGNATURE) { $end = $i; break }
    }
    if ($end -lt 0) { throw "$Url does not end in a zip end-of-central-directory record" }

    $entryCount = [BitConverter]::ToUInt16($bytes, $end + 10)
    $directorySize = [BitConverter]::ToUInt32($bytes, $end + 12)
    $directoryOffset = [BitConverter]::ToUInt32($bytes, $end + 16)
    if ($entryCount -eq 0xFFFF -or $directoryOffset -eq 0xFFFFFFFF) {
        throw "$Url is a Zip64 archive, which this script does not read"
    }

    # Use the central directory from the tail when it fits, else fetch it
    if ($directoryOffset -ge $tail.Start) {
        $pos = [int]($directoryOffset - $tail.Start)
    } else {
        $bytes = (Get-ByteRange $directoryOffset ($directoryOffset + $directorySize - 1)).Bytes
        $pos = 0
    }

    # Each entry is a 46-byte fixed header, then name, extra field and comment
    for ($n = 0; $n -lt $entryCount; $n++) {
        if ([BitConverter]::ToUInt32($bytes, $pos) -ne $ENTRY_SIGNATURE) {
            throw "Central directory entry $n of $Url is malformed"
        }
        $nameLength = [BitConverter]::ToUInt16($bytes, $pos + 28)
        $extraLength = [BitConverter]::ToUInt16($bytes, $pos + 30)
        $commentLength = [BitConverter]::ToUInt16($bytes, $pos + 32)
        [Text.Encoding]::UTF8.GetString($bytes, $pos + 46, $nameLength)
        $pos += 46 + $nameLength + $extraLength + $commentLength
    }
}

# Start again from the tail on any failure, since a zip replaced between two
# requests leaves the first one's offsets useless
for ($attempt = 0; ; $attempt++) {
    try {
        $names = Get-EntryNames
        break
    } catch {
        if ($attempt -ge $RETRY_DELAYS.Count) { throw }
        $delay = $RETRY_DELAYS[$attempt]
        Write-Host "$_; retrying in $delay seconds"
        Start-Sleep -Seconds $delay
    }
}
$names

$client.Dispose()
