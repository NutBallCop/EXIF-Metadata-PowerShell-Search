<#
.SYNOPSIS
    Recursively searches ComfyUI PNG metadata without ExifTool.

.DESCRIPTION
    Recursively enumerates PNG files below a root directory and reads PNG
    textual metadata directly from tEXt, zTXt, and iTXt chunks.

    ComfyUI normally stores its JSON metadata under the named fields:
      - prompt
      - workflow

    The image pixels are not decoded. Large IDAT chunks are skipped, making
    this suitable for searching dozens or hundreds of large render outputs.

    Console metadata display is selectable:
      - Full mode dumps complete Prompt and Workflow JSON.
      - Summary mode shows field names, chunk types, and character lengths.
      - None mode suppresses per-file metadata echo and is the default.
      - Parser exceptions are always reported.

    CSV export creates one row per unique FullPath and includes the complete,
    untruncated original positive prompt when it can be resolved. Prompt
    extraction prefers the sampler's positive-conditioning branch, then falls
    back to CLIPTextEncode inputs.text and workflow widgets_values anchors.

    Search modes:
      String             - case-insensitive substring or wildcard search
      Regex              - case-insensitive regular-expression search
      RegexCaseSensitive - case-sensitive regular-expression search

.NOTES
    Designed for Windows PowerShell 5.1 / PowerShell ISE and PowerShell 7+.
    No exiftool.exe and no third-party PowerShell module are required.

    This version avoids generic PowerShell List[object] result collections
    because Windows PowerShell 5.1 can throw "Argument types do not match"
    while converting a matched generic collection into an array.

    CSV rows are deduplicated case-insensitively by FullPath immediately
    before export.

.EXAMPLE
    .\EXIF-MetaData-PowerShell-Search-v1.ps1

.EXAMPLE
    .\EXIF-MetaData-PowerShell-Search-v1.ps1 `
        -Path 'D:\AI\ComfyUI\output' `
        -SearchString 'Aircraft Hangar' `
        -MatchType String `
        -MetadataDisplayMode Summary

.EXAMPLE
    .\EXIF-MetaData-PowerShell-Search-v1.ps1 `
        -Path 'D:\AI\ComfyUI\output' `
        -SearchString 'flux1-krea-dev.*\.safetensors' `
        -MatchType Regex `
        -CsvPath 'D:\Results\ComfyMatches.csv'

.EXAMPLE
    .\EXIF-MetaData-PowerShell-Search-v1.ps1 `
        -Path 'D:\AI\ComfyUI\output' `
        -SearchString 'Aircraft Hangar' `
        -MatchType RegexCaseSensitive
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Path,

    [Parameter(Mandatory = $false)]
    [string]$SearchString,

    [Parameter(Mandatory = $false)]
    [ValidateSet('String', 'Regex', 'RegexCaseSensitive')]
    [string]$MatchType,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Full', 'Summary', 'None')]
    [string]$MetadataDisplayMode,

    [Parameter(Mandatory = $false)]
    [string]$CsvPath,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 1024)]
    [int]$MaximumTextChunkMB = 128,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 100)]
    [int]$MaximumDisplayedErrors = 10)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# The C# reader avoids differences in PowerShell's handling of binary streams
# and constructors across Windows PowerShell 5.1 and PowerShell 7.
if ($null -eq ('ComfyPngMetadata.PngTextReader' -as [type])) {
    $readerSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace ComfyPngMetadata
{
    public sealed class PngTextEntry
    {
        public string ChunkType { get; set; }
        public string Keyword { get; set; }
        public string Text { get; set; }
        public bool Compressed { get; set; }
    }

    public static class PngTextReader
    {
        private static readonly byte[] PngSignature =
        {
            137, 80, 78, 71, 13, 10, 26, 10
        };

        private static readonly Encoding Latin1 =
            Encoding.GetEncoding(28591);

        private static readonly Encoding Utf8 =
            new UTF8Encoding(false, false);

        public static List<PngTextEntry> Read(
            string path,
            long maximumTextChunkBytes)
        {
            if (String.IsNullOrWhiteSpace(path))
            {
                throw new ArgumentException("PNG path is empty.", "path");
            }

            List<PngTextEntry> results =
                new List<PngTextEntry>();

            using (FileStream stream = new FileStream(
                path,
                FileMode.Open,
                FileAccess.Read,
                FileShare.ReadWrite | FileShare.Delete))
            using (BinaryReader reader = new BinaryReader(stream))
            {
                ValidateSignature(reader);

                while (stream.Position < stream.Length)
                {
                    uint chunkLengthUnsigned = ReadUInt32BigEndian(reader);
                    long chunkLength = (long)chunkLengthUnsigned;

                    byte[] chunkTypeBytes = reader.ReadBytes(4);

                    if (chunkTypeBytes.Length != 4)
                    {
                        throw new InvalidDataException(
                            "Unexpected end of file while reading PNG chunk type.");
                    }

                    string chunkType =
                        Encoding.ASCII.GetString(chunkTypeBytes);

                    long remainingBytes =
                        stream.Length - stream.Position;

                    // remainingBytes includes chunk data and four-byte CRC.
                    if (chunkLength + 4L > remainingBytes)
                    {
                        throw new InvalidDataException(
                            "PNG chunk '" + chunkType +
                            "' extends beyond the end of the file.");
                    }

                    bool isTextChunk =
                        chunkType == "tEXt" ||
                        chunkType == "zTXt" ||
                        chunkType == "iTXt";

                    if (!isTextChunk)
                    {
                        stream.Seek(
                            chunkLength + 4L,
                            SeekOrigin.Current);

                        if (chunkType == "IEND")
                        {
                            break;
                        }

                        continue;
                    }

                    if (chunkLength > maximumTextChunkBytes)
                    {
                        throw new InvalidDataException(
                            "PNG text chunk '" + chunkType +
                            "' is larger than the configured maximum of " +
                            maximumTextChunkBytes + " bytes.");
                    }

                    if (chunkLength > Int32.MaxValue)
                    {
                        throw new InvalidDataException(
                            "PNG text chunk is too large to allocate.");
                    }

                    byte[] data = reader.ReadBytes((int)chunkLength);

                    if (data.Length != (int)chunkLength)
                    {
                        throw new InvalidDataException(
                            "Unexpected end of file in PNG chunk '" +
                            chunkType + "'.");
                    }

                    byte[] crc = reader.ReadBytes(4);

                    if (crc.Length != 4)
                    {
                        throw new InvalidDataException(
                            "Unexpected end of file after PNG chunk '" +
                            chunkType + "'.");
                    }

                    PngTextEntry entry = null;

                    if (chunkType == "tEXt")
                    {
                        entry = ParseText(data);
                    }
                    else if (chunkType == "zTXt")
                    {
                        entry = ParseCompressedText(data);
                    }
                    else if (chunkType == "iTXt")
                    {
                        entry = ParseInternationalText(data);
                    }

                    if (entry != null)
                    {
                        entry.ChunkType = chunkType;
                        results.Add(entry);
                    }
                }
            }

            return results;
        }

        private static void ValidateSignature(BinaryReader reader)
        {
            byte[] actual = reader.ReadBytes(8);

            if (actual.Length != PngSignature.Length)
            {
                throw new InvalidDataException(
                    "The file is too short to be a PNG.");
            }

            for (int index = 0;
                 index < PngSignature.Length;
                 index++)
            {
                if (actual[index] != PngSignature[index])
                {
                    throw new InvalidDataException(
                        "The file does not have a valid PNG signature.");
                }
            }
        }

        private static uint ReadUInt32BigEndian(BinaryReader reader)
        {
            byte[] bytes = reader.ReadBytes(4);

            if (bytes.Length != 4)
            {
                throw new EndOfStreamException(
                    "Unexpected end of file while reading PNG chunk length.");
            }

            return
                ((uint)bytes[0] << 24) |
                ((uint)bytes[1] << 16) |
                ((uint)bytes[2] << 8) |
                bytes[3];
        }

        private static int FindNull(
            byte[] data,
            int startIndex)
        {
            for (int index = startIndex;
                 index < data.Length;
                 index++)
            {
                if (data[index] == 0)
                {
                    return index;
                }
            }

            return -1;
        }

        private static byte[] CopyRange(
            byte[] source,
            int offset,
            int count)
        {
            if (count < 0 ||
                offset < 0 ||
                offset + count > source.Length)
            {
                throw new ArgumentOutOfRangeException(
                    "Invalid byte range.");
            }

            byte[] destination = new byte[count];

            if (count > 0)
            {
                Buffer.BlockCopy(
                    source,
                    offset,
                    destination,
                    0,
                    count);
            }

            return destination;
        }

        private static PngTextEntry ParseText(byte[] data)
        {
            int separator = FindNull(data, 0);

            if (separator <= 0)
            {
                return null;
            }

            string keyword =
                Latin1.GetString(data, 0, separator);

            int textOffset = separator + 1;
            int textLength = data.Length - textOffset;

            string text = textLength > 0
                ? Latin1.GetString(data, textOffset, textLength)
                : String.Empty;

            return new PngTextEntry
            {
                Keyword = keyword,
                Text = text,
                Compressed = false
            };
        }

        private static PngTextEntry ParseCompressedText(
            byte[] data)
        {
            int separator = FindNull(data, 0);

            if (separator <= 0)
            {
                return null;
            }

            int methodOffset = separator + 1;

            if (methodOffset >= data.Length)
            {
                return null;
            }

            byte compressionMethod = data[methodOffset];

            if (compressionMethod != 0)
            {
                throw new InvalidDataException(
                    "Unsupported zTXt compression method " +
                    compressionMethod + ".");
            }

            int compressedOffset = methodOffset + 1;
            int compressedLength =
                data.Length - compressedOffset;

            if (compressedLength < 1)
            {
                return null;
            }

            byte[] compressed = CopyRange(
                data,
                compressedOffset,
                compressedLength);

            byte[] expanded = InflateZlib(compressed);

            return new PngTextEntry
            {
                Keyword = Latin1.GetString(
                    data,
                    0,
                    separator),
                Text = Latin1.GetString(expanded),
                Compressed = true
            };
        }

        private static PngTextEntry ParseInternationalText(
            byte[] data)
        {
            int keywordEnd = FindNull(data, 0);

            if (keywordEnd <= 0)
            {
                return null;
            }

            int position = keywordEnd + 1;

            if (position + 2 > data.Length)
            {
                return null;
            }

            byte compressionFlag = data[position];
            byte compressionMethod = data[position + 1];
            position += 2;

            if (compressionFlag != 0 &&
                compressionFlag != 1)
            {
                throw new InvalidDataException(
                    "Invalid iTXt compression flag " +
                    compressionFlag + ".");
            }

            if (compressionFlag == 1 &&
                compressionMethod != 0)
            {
                throw new InvalidDataException(
                    "Unsupported iTXt compression method " +
                    compressionMethod + ".");
            }

            int languageEnd = FindNull(data, position);

            if (languageEnd < 0)
            {
                return null;
            }

            position = languageEnd + 1;

            int translatedKeywordEnd =
                FindNull(data, position);

            if (translatedKeywordEnd < 0)
            {
                return null;
            }

            position = translatedKeywordEnd + 1;

            byte[] textBytes = CopyRange(
                data,
                position,
                data.Length - position);

            if (compressionFlag == 1)
            {
                textBytes = InflateZlib(textBytes);
            }

            return new PngTextEntry
            {
                Keyword = Latin1.GetString(
                    data,
                    0,
                    keywordEnd),
                Text = Utf8.GetString(textBytes),
                Compressed = compressionFlag == 1
            };
        }

        private static byte[] InflateZlib(
            byte[] compressed)
        {
            if (compressed == null ||
                compressed.Length < 6)
            {
                throw new InvalidDataException(
                    "The zlib stream is too short.");
            }

            int cmf = compressed[0];
            int flg = compressed[1];

            if ((cmf & 0x0F) != 8)
            {
                throw new InvalidDataException(
                    "Unsupported zlib compression method.");
            }

            if ((((cmf * 256) + flg) % 31) != 0)
            {
                throw new InvalidDataException(
                    "Invalid zlib header checksum.");
            }

            int payloadOffset = 2;

            // FDICT bit: skip the optional four-byte dictionary identifier.
            if ((flg & 0x20) != 0)
            {
                payloadOffset += 4;
            }

            // Remove the two-byte zlib header and four-byte Adler-32 trailer.
            int payloadLength =
                compressed.Length - payloadOffset - 4;

            if (payloadLength <= 0)
            {
                throw new InvalidDataException(
                    "The zlib stream has no DEFLATE payload.");
            }

            using (MemoryStream input = new MemoryStream(
                compressed,
                payloadOffset,
                payloadLength,
                false))
            using (DeflateStream inflater = new DeflateStream(
                input,
                CompressionMode.Decompress))
            using (MemoryStream output = new MemoryStream())
            {
                inflater.CopyTo(output);
                return output.ToArray();
            }
        }
    }
}
'@

    try {
        Add-Type `
            -TypeDefinition $readerSource `
            -Language CSharp `
            -ErrorAction Stop
    }
    catch {
        Write-Host (
            "Unable to initialize the PNG metadata reader: " +
            $_.Exception.Message
        ) -ForegroundColor Red

        exit 1
    }
}

function Test-SearchMatch {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        [ValidateSet('String', 'Regex', 'RegexCaseSensitive')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [string]$LiteralSearch,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Management.Automation.WildcardPattern]$Wildcard,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Text.RegularExpressions.Regex]$Regex
    )

    if ($Mode -eq 'Regex' -or
        $Mode -eq 'RegexCaseSensitive') {
        return $Regex.IsMatch($Text)
    }

    if ($null -ne $Wildcard) {
        return $Wildcard.IsMatch($Text)
    }

    return (
        $Text.IndexOf(
            $LiteralSearch,
            [System.StringComparison]::OrdinalIgnoreCase
        ) -ge 0
    )
}

function Get-MatchExcerpt {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        [string]$SearchText,

        [Parameter(Mandatory = $true)]
        [ValidateSet('String', 'Regex', 'RegexCaseSensitive')]
        [string]$Mode,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Text.RegularExpressions.Regex]$Regex
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }

    $matchIndex = 0
    $matchLength = 0

    if (($Mode -eq 'Regex' -or
        $Mode -eq 'RegexCaseSensitive') -and
        $null -ne $Regex) {
        $match = $Regex.Match($Text)

        if ($match.Success) {
            $matchIndex = $match.Index
            $matchLength = $match.Length
        }
    }
    else {
        $literalCandidate = $SearchText
        $containsWildcard = $SearchText.IndexOfAny(
            [char[]]@('*', '?', '[', ']')
        ) -ge 0

        if ($containsWildcard) {
            $literalParts = @(
                [System.Text.RegularExpressions.Regex]::Split(
                    $SearchText,
                    '[\*\?\[\]]+'
                ) |
                Where-Object {
                    -not [string]::IsNullOrWhiteSpace($_)
                } |
                Sort-Object Length -Descending
            )

            if ($literalParts.Count -gt 0) {
                $literalCandidate = [string]$literalParts[0]
            }
            else {
                $literalCandidate = ''
            }
        }

        if (-not [string]::IsNullOrEmpty($literalCandidate)) {
            $foundIndex = $Text.IndexOf(
                $literalCandidate,
                [System.StringComparison]::OrdinalIgnoreCase
            )

            if ($foundIndex -ge 0) {
                $matchIndex = $foundIndex
                $matchLength = $literalCandidate.Length
            }
        }
    }

    $start = [Math]::Max(0, $matchIndex - 120)
    $requestedLength = [Math]::Max(
        420,
        $matchLength + 240
    )

    $length = [Math]::Min(
        $requestedLength,
        $Text.Length - $start
    )

    $excerpt = $Text.Substring($start, $length)

    $excerpt = [System.Text.RegularExpressions.Regex]::Replace(
        $excerpt,
        '\s+',
        ' '
    ).Trim()

    if ($start -gt 0) {
        $excerpt = '...' + $excerpt
    }

    if (($start + $length) -lt $Text.Length) {
        $excerpt += '...'
    }

    return $excerpt
}



function Get-ObjectPropertyValue {
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        $Object,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]

    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function Get-ReferencedNodeId {
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        $Value
    )

    if ($null -eq $Value -or
        $Value -is [string]) {
        return $null
    }

    if ($Value -is [System.Array] -or
        $Value -is [System.Collections.IList]) {
        if ($Value.Count -ge 1 -and
            $null -ne $Value[0]) {
            return [string]$Value[0]
        }
    }

    return $null
}

function Get-PromptTextFromNodeBranch {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$NodeMap,

        [Parameter(Mandatory = $true)]
        [string]$NodeId,

        [Parameter(Mandatory = $true)]
        [hashtable]$Visited
    )

    if ([string]::IsNullOrWhiteSpace($NodeId) -or
        $Visited.ContainsKey($NodeId) -or
        -not $NodeMap.ContainsKey($NodeId)) {
        return @()
    }

    $Visited[$NodeId] = $true
    $node = $NodeMap[$NodeId]
    $results = @()
    $inputs = Get-ObjectPropertyValue -Object $node -Name 'inputs'

    if ($null -ne $inputs) {
        $textValue = Get-ObjectPropertyValue `
            -Object $inputs `
            -Name 'text'

        if ($textValue -is [string] -and
            -not [string]::IsNullOrWhiteSpace($textValue)) {
            $results += $textValue
        }

        foreach ($inputProperty in $inputs.PSObject.Properties) {
            $referencedNodeId = Get-ReferencedNodeId `
                -Value $inputProperty.Value

            if (-not [string]::IsNullOrWhiteSpace(
                $referencedNodeId
            ) -and
                $NodeMap.ContainsKey($referencedNodeId)) {
                $results += @(
                    Get-PromptTextFromNodeBranch `
                        -NodeMap $NodeMap `
                        -NodeId $referencedNodeId `
                        -Visited $Visited
                )
            }
        }
    }

    return @(
        $results |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace($_)
        } |
        Select-Object -Unique
    )
}

function Convert-JsonStringCapture {
    param(
        [Parameter(Mandatory = $true)]
        [string]$CapturedText
    )

    try {
        # Let the JSON parser decode escaped quotes, slashes, and Unicode.
        return (
            ('"' + $CapturedText + '"') |
            ConvertFrom-Json
        )
    }
    catch {
        return $CapturedText
    }
}

function Test-LikelyNegativePrompt {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $negativeTerms = @(
        'deformed',
        'low quality',
        'blurry',
        'pixelated',
        'poorly drawn',
        'mutated',
        'extra fingers',
        'watermark',
        'oversaturated',
        'overexposed',
        'bad anatomy',
        'worst quality'
    )

    $hits = 0

    foreach ($term in $negativeTerms) {
        if ($Text.IndexOf(
            $term,
            [System.StringComparison]::OrdinalIgnoreCase
        ) -ge 0) {
            $hits++
        }
    }

    return $hits -ge 2
}

function Get-ComfyOriginalPrompt {
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PromptJson,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$WorkflowJson
    )

    $positiveCandidates = @()
    $fallbackCandidates = @()
    $source = ''
    $parseNotes = @()

    if (-not [string]::IsNullOrWhiteSpace($PromptJson)) {
        try {
            $promptObject = $PromptJson | ConvertFrom-Json
            $nodeMap = @{}

            foreach ($nodeProperty in $promptObject.PSObject.Properties) {
                $nodeMap[[string]$nodeProperty.Name] =
                    $nodeProperty.Value
            }

            # Prefer prompt text reachable from a sampler's positive input.
            foreach ($nodeProperty in $promptObject.PSObject.Properties) {
                $node = $nodeProperty.Value
                $inputs = Get-ObjectPropertyValue `
                    -Object $node `
                    -Name 'inputs'

                if ($null -eq $inputs) {
                    continue
                }

                $positiveInput = Get-ObjectPropertyValue `
                    -Object $inputs `
                    -Name 'positive'

                $positiveNodeId = Get-ReferencedNodeId `
                    -Value $positiveInput

                if (-not [string]::IsNullOrWhiteSpace(
                    $positiveNodeId
                )) {
                    $visited = @{}

                    $positiveCandidates += @(
                        Get-PromptTextFromNodeBranch `
                            -NodeMap $nodeMap `
                            -NodeId $positiveNodeId `
                            -Visited $visited
                    )
                }
            }

            # General JSON fallback: CLIPTextEncode inputs.text.
            foreach ($nodeProperty in $promptObject.PSObject.Properties) {
                $node = $nodeProperty.Value
                $classType = [string](
                    Get-ObjectPropertyValue `
                        -Object $node `
                        -Name 'class_type'
                )

                $inputs = Get-ObjectPropertyValue `
                    -Object $node `
                    -Name 'inputs'

                if ($classType -ieq 'CLIPTextEncode' -and
                    $null -ne $inputs) {
                    $textValue = Get-ObjectPropertyValue `
                        -Object $inputs `
                        -Name 'text'

                    if ($textValue -is [string] -and
                        -not [string]::IsNullOrWhiteSpace(
                            $textValue
                        )) {
                        $fallbackCandidates += $textValue
                    }
                }
            }
        }
        catch {
            $parseNotes += (
                'Prompt JSON parsing failed: ' +
                $_.Exception.Message
            )
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($WorkflowJson)) {
        try {
            $workflowObject = $WorkflowJson | ConvertFrom-Json
            $workflowNodes = Get-ObjectPropertyValue `
                -Object $workflowObject `
                -Name 'nodes'

            foreach ($node in @($workflowNodes)) {
                $nodeType = [string](
                    Get-ObjectPropertyValue `
                        -Object $node `
                        -Name 'type'
                )

                if ($nodeType -ine 'CLIPTextEncode') {
                    continue
                }

                $widgetsValues = Get-ObjectPropertyValue `
                    -Object $node `
                    -Name 'widgets_values'

                if (($widgetsValues -is [System.Array] -or
                    $widgetsValues -is [System.Collections.IList]) -and
                    $widgetsValues.Count -ge 1 -and
                    $widgetsValues[0] -is [string] -and
                    -not [string]::IsNullOrWhiteSpace(
                        [string]$widgetsValues[0]
                    )) {
                    $fallbackCandidates += [string]$widgetsValues[0]
                }
            }
        }
        catch {
            $parseNotes += (
                'Workflow JSON parsing failed: ' +
                $_.Exception.Message
            )
        }
    }

    # Regex fallbacks use the two stable structures called out in the
    # requirements:
    #   {"inputs": {"text": "...", "clip": [
    #   ,"widgets_values": ["..."]}],
    if ($positiveCandidates.Count -eq 0 -and
        $fallbackCandidates.Count -eq 0) {

        if (-not [string]::IsNullOrWhiteSpace($PromptJson)) {
            $inputTextPattern = New-Object `
                System.Text.RegularExpressions.Regex `
                -ArgumentList @(
                    '"inputs"\s*:\s*\{.*?"text"\s*:\s*"(?<text>(?:\\.|[^"\\])*)"\s*,\s*"clip"\s*:\s*\[',
                    (
                        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase `
                        -bor [System.Text.RegularExpressions.RegexOptions]::Singleline
                    )
                )

            foreach ($match in $inputTextPattern.Matches(
                $PromptJson
            )) {
                $fallbackCandidates += Convert-JsonStringCapture `
                    -CapturedText $match.Groups['text'].Value
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($WorkflowJson)) {
            $widgetsPattern = New-Object `
                System.Text.RegularExpressions.Regex `
                -ArgumentList @(
                    '"widgets_values"\s*:\s*\[\s*"(?<text>(?:\\.|[^"\\])*)"\s*\]\s*\}',
                    (
                        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase `
                        -bor [System.Text.RegularExpressions.RegexOptions]::Singleline
                    )
                )

            foreach ($match in $widgetsPattern.Matches(
                $WorkflowJson
            )) {
                $fallbackCandidates += Convert-JsonStringCapture `
                    -CapturedText $match.Groups['text'].Value
            }
        }
    }

    $positiveCandidates = @(
        $positiveCandidates |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace($_)
        } |
        Select-Object -Unique
    )

    $fallbackCandidates = @(
        $fallbackCandidates |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace($_)
        } |
        Select-Object -Unique
    )

    $selectedPrompts = @()

    if ($positiveCandidates.Count -gt 0) {
        $selectedPrompts = $positiveCandidates
        $source = 'Sampler positive-conditioning branch'
    }
    elseif ($fallbackCandidates.Count -gt 0) {
        $nonNegativeCandidates = @(
            $fallbackCandidates |
            Where-Object {
                -not (Test-LikelyNegativePrompt -Text $_)
            }
        )

        if ($nonNegativeCandidates.Count -gt 0) {
            $selectedPrompts = @(
                $nonNegativeCandidates |
                Sort-Object Length -Descending |
                Select-Object -First 1
            )
        }
        else {
            $selectedPrompts = @(
                $fallbackCandidates |
                Sort-Object Length -Descending |
                Select-Object -First 1
            )
        }

        $source = 'CLIPTextEncode/widgets_values fallback'
    }

    $originalPrompt = ''

    if ($selectedPrompts.Count -gt 0) {
        # Preserve every distinct positive text component without truncation.
        $originalPrompt = (
            $selectedPrompts |
            Select-Object -Unique
        ) -join [Environment]::NewLine
    }

    return [pscustomobject]@{
        OriginalPrompt      = $originalPrompt
        ExtractionSource    = $source
        PositiveTextCount   = $positiveCandidates.Count
        CandidateTextCount  = $fallbackCandidates.Count
        ParseNotes          = ($parseNotes -join ' | ')
    }
}

function Write-MetadataFieldDebug {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FieldName,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Entries,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Full', 'Summary', 'None')]
        [string]$DisplayMode
    )

    if ($null -eq $Entries -or $Entries.Count -eq 0) {
        Write-Host (
            "  WARNING: No '$FieldName' metadata field was extracted."
        ) -ForegroundColor Yellow

        return
    }

    $entryNumber = 0

    foreach ($entry in $Entries) {
        $entryNumber++
        $fieldText = [string]$entry.Text

        if ([string]::IsNullOrEmpty($fieldText)) {
            Write-Host (
                "  WARNING: '$FieldName' field #$entryNumber was extracted " +
                'but its value is null or zero length.'
            ) -ForegroundColor Yellow

            continue
        }

        Write-Host (
            "  $FieldName field #$entryNumber extracted successfully " +
            "[$($entry.ChunkType), $($fieldText.Length) characters]"
        ) -ForegroundColor Cyan

        if ($DisplayMode -eq 'Full') {
            Write-Host (
                "  ----- BEGIN FULL $FieldName METADATA -----"
            ) -ForegroundColor DarkCyan

            Write-Host $fieldText

            Write-Host (
                "  ----- END FULL $FieldName METADATA -----"
            ) -ForegroundColor DarkCyan
        }
    }
}

function Write-FileExtractionDebug {
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo]$File,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$MetadataEntries,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Full', 'Summary', 'None')]
        [string]$DisplayMode
    )

    Write-Host ''
    Write-Host (
        '[EXTRACTION DEBUG] {0}' -f
        $File.FullName
    ) -ForegroundColor Magenta

    if ($null -eq $MetadataEntries -or
        $MetadataEntries.Count -eq 0) {
        Write-Host (
            '  WARNING: No PNG textual metadata was extracted from this file.'
        ) -ForegroundColor Yellow

        return
    }

    Write-Host (
        '  PNG text chunks extracted: {0}' -f
        $MetadataEntries.Count
    ) -ForegroundColor DarkCyan

    $keywords = @(
        $MetadataEntries |
        ForEach-Object {
            if ([string]::IsNullOrWhiteSpace($_.Keyword)) {
                '<empty keyword>'
            }
            else {
                $_.Keyword
            }
        } |
        Select-Object -Unique
    )

    Write-Host (
        '  Extracted keyword(s): {0}' -f
        ($keywords -join ', ')
    ) -ForegroundColor DarkCyan

    $promptEntries = @(
        $MetadataEntries |
        Where-Object {
            $_.Keyword -ieq 'prompt'
        }
    )

    $workflowEntries = @(
        $MetadataEntries |
        Where-Object {
            $_.Keyword -ieq 'workflow'
        }
    )

    Write-MetadataFieldDebug `
        -FieldName 'Prompt' `
        -Entries $promptEntries `
        -DisplayMode $DisplayMode

    Write-MetadataFieldDebug `
        -FieldName 'Workflow' `
        -Entries $workflowEntries `
        -DisplayMode $DisplayMode
}

# ---------------------------------------------------------------------------
# Input
# ---------------------------------------------------------------------------

if ([string]::IsNullOrWhiteSpace($Path)) {
    $Path = Read-Host 'Enter the root directory to search recursively'
}

$Path = $Path.Trim().Trim('"')

if ([string]::IsNullOrWhiteSpace($Path) -or
    -not (Test-Path -LiteralPath $Path -PathType Container)) {
    Write-Host "Directory not found: $Path" -ForegroundColor Red
    exit 1
}

$root = (Resolve-Path -LiteralPath $Path).ProviderPath

if ([string]::IsNullOrEmpty($SearchString)) {
    $SearchString = Read-Host `
        'Enter the metadata text, wildcard, or regex to find'
}

if ([string]::IsNullOrEmpty($SearchString)) {
    Write-Host 'The search value cannot be empty.' -ForegroundColor Red
    exit 1
}

if ([string]::IsNullOrWhiteSpace($MatchType)) {
    Write-Host ''
    Write-Host 'Choose search mode:'
    Write-Host '[1] Case-insensitive string/wildcard search'
    Write-Host '[2] Case-insensitive regular-expression search'
    Write-Host '[3] Case-sensitive regular-expression search'

    $selection = Read-Host 'Enter 1, 2, or 3 (default: 1)'

    $MatchType = switch ($selection) {
        '2' { 'Regex' }
        '3' { 'RegexCaseSensitive' }
        default { 'String' }
    }
}

if ([string]::IsNullOrWhiteSpace($MetadataDisplayMode)) {
    Write-Host ''
    Write-Host 'Do you want metadata displayed in console?'
    Write-Host '[1] Full metadata'
    Write-Host '[2] Summaries only'
    Write-Host '[3] No metadata'

    $displaySelection = Read-Host 'Enter 1, 2, or 3 (default: 3)'

    $MetadataDisplayMode = switch ($displaySelection) {
        '1' { 'Full' }
        '2' { 'Summary' }
        default { 'None' }
    }
}

# ---------------------------------------------------------------------------
# Compile matcher once.
# ---------------------------------------------------------------------------

$compiledRegex = $null
$compiledWildcard = $null

if ($MatchType -eq 'Regex' -or
    $MatchType -eq 'RegexCaseSensitive') {
    try {
        $regexOptions =
            [System.Text.RegularExpressions.RegexOptions]::CultureInvariant

        if ($MatchType -eq 'Regex') {
            $regexOptions =
                $regexOptions `
                -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        }

        $compiledRegex = New-Object `
            System.Text.RegularExpressions.Regex `
            -ArgumentList @(
                $SearchString,
                $regexOptions
            )
    }
    catch {
        Write-Host (
            "Invalid regular expression: " +
            $_.Exception.Message
        ) -ForegroundColor Red

        exit 1
    }
}
else {
    $containsWildcard = $SearchString.IndexOfAny(
        [char[]]@('*', '?', '[', ']')
    ) -ge 0

    if ($containsWildcard) {
        try {
            # Wrap the expression so wildcard input searches within the
            # metadata value rather than requiring a whole-value match.
            $wildcardExpression = '*' + $SearchString + '*'

            $compiledWildcard = New-Object `
                System.Management.Automation.WildcardPattern `
                -ArgumentList @(
                    $wildcardExpression,
                    [System.Management.Automation.WildcardOptions]::IgnoreCase
                )
        }
        catch {
            Write-Host (
                "Invalid wildcard expression: " +
                $_.Exception.Message
            ) -ForegroundColor Red

            exit 1
        }
    }
}

# ---------------------------------------------------------------------------
# Enumerate PNG files recursively.
# ---------------------------------------------------------------------------

$enumerationErrors = @()

$pngFiles = @(
    Get-ChildItem `
        -LiteralPath $root `
        -Recurse `
        -File `
        -Force `
        -ErrorAction SilentlyContinue `
        -ErrorVariable +enumerationErrors |
    Where-Object {
        $_.Extension -ieq '.png'
    }
)

if ($pngFiles.Count -eq 0) {
    Write-Host (
        "No PNG files were found under '$root'."
    ) -ForegroundColor Yellow

    exit 0
}

Write-Host ''

Write-Host (
    "Scanning {0:N0} PNG file(s) under '{1}'..." -f
    $pngFiles.Count,
    $root
) -ForegroundColor Cyan

switch ($MetadataDisplayMode) {
    'Full' {
        Write-Host (
            'Metadata display: FULL. Complete Prompt and Workflow JSON will ' +
            'be dumped before search matching.'
        ) -ForegroundColor Magenta
    }

    'Summary' {
        Write-Host (
            'Metadata display: SUMMARY. Field names, chunk types, and lengths ' +
            'will be shown without JSON payloads.'
        ) -ForegroundColor Magenta
    }

    default {
        Write-Host (
            'Metadata display: NONE. Per-file extraction output is suppressed.'
        ) -ForegroundColor DarkCyan
    }
}

$maximumTextChunkBytes =
    [long]$MaximumTextChunkMB * 1MB

# Ordinary PowerShell arrays are used here deliberately. Windows PowerShell
# 5.1 can throw "Argument types do not match" when a generic List[object] is
# wrapped in @() or embedded in a PSCustomObject after the first match.
$fileResults = @()
$csvRows = @()
$readErrors = @()
$totalMatchedFields = 0

$rootWithoutTrailingSeparator = $root.TrimEnd(
    [System.IO.Path]::DirectorySeparatorChar,
    [System.IO.Path]::AltDirectorySeparatorChar
)

# ---------------------------------------------------------------------------
# Scan.
# ---------------------------------------------------------------------------

for ($fileIndex = 0;
     $fileIndex -lt $pngFiles.Count;
     $fileIndex++) {

    $file = $pngFiles[$fileIndex]

    Write-Progress `
        -Activity 'Searching ComfyUI PNG metadata' `
        -Status (
            'File {0:N0} of {1:N0}: {2}' -f
            ($fileIndex + 1),
            $pngFiles.Count,
            $file.Name
        ) `
        -PercentComplete (
            (($fileIndex + 1) / $pngFiles.Count) * 100
        )

    try {
        $metadataEntries = @(
            [ComfyPngMetadata.PngTextReader]::Read(
                $file.FullName,
                $maximumTextChunkBytes
            )
        )
    }
    catch {
        $errorMessage = $_.Exception.Message

        $readErrors += [pscustomobject]@{
            FullPath = $file.FullName
            Error    = $errorMessage
        }

        Write-Host ''
        Write-Host (
            '[EXTRACTION DEBUG] {0}' -f
            $file.FullName
        ) -ForegroundColor Magenta

        Write-Host (
            '  ERROR: Metadata extraction threw an exception.'
        ) -ForegroundColor Red

        Write-Host (
            '  Exception: {0}' -f
            $errorMessage
        ) -ForegroundColor Red

        continue
    }

    if ($MetadataDisplayMode -ne 'None') {
        Write-FileExtractionDebug `
            -File $file `
            -MetadataEntries $metadataEntries `
            -DisplayMode $MetadataDisplayMode
    }

    if ($null -eq $metadataEntries -or
        $metadataEntries.Count -eq 0) {
        continue
    }

    $promptLength = 0
    $workflowLength = 0
    $promptJsonParts = @()
    $workflowJsonParts = @()

    foreach ($entry in $metadataEntries) {
        if ($entry.Keyword -ieq 'prompt') {
            $promptLength += $entry.Text.Length
            $promptJsonParts += [string]$entry.Text
        }

        if ($entry.Keyword -ieq 'workflow') {
            $workflowLength += $entry.Text.Length
            $workflowJsonParts += [string]$entry.Text
        }
    }

    $promptJson = $promptJsonParts -join [Environment]::NewLine
    $workflowJson = $workflowJsonParts -join [Environment]::NewLine

    $promptExtraction = Get-ComfyOriginalPrompt `
        -PromptJson $promptJson `
        -WorkflowJson $workflowJson

    $matches = @()

    foreach ($entry in $metadataEntries) {
        # Search both the field name and its value.
        $searchableText =
            $entry.Keyword +
            [Environment]::NewLine +
            $entry.Text

        $matched = Test-SearchMatch `
            -Text $searchableText `
            -Mode $MatchType `
            -LiteralSearch $SearchString `
            -Wildcard $compiledWildcard `
            -Regex $compiledRegex

        if (-not $matched) {
            continue
        }

        Write-Host (
            "  [MATCH DEBUG] '$SearchString' matched field " +
            "'$($entry.Keyword)' in '$($file.Name)'."
        ) -ForegroundColor Green

        $excerpt = Get-MatchExcerpt `
            -Text $entry.Text `
            -SearchText $SearchString `
            -Mode $MatchType `
            -Regex $compiledRegex

        $matches += [pscustomobject]@{
            ChunkType = $entry.ChunkType
            Keyword   = $entry.Keyword
            Length    = $entry.Text.Length
            Excerpt   = $excerpt
        }
    }

    if ($matches.Count -gt 0) {
        $totalMatchedFields += $matches.Count

        $trimCharacters = [char[]]@(
            [System.IO.Path]::DirectorySeparatorChar,
            [System.IO.Path]::AltDirectorySeparatorChar
        )

        $relativePath = $file.FullName.Substring(
            $rootWithoutTrailingSeparator.Length
        ).TrimStart($trimCharacters)

        $matchedFields = @(
            $matches |
            ForEach-Object {
                $_.Keyword
            } |
            Select-Object -Unique
        )

        $combinedExcerpts = (
            $matches |
            ForEach-Object {
                '{0}: {1}' -f
                $_.Keyword,
                $_.Excerpt
            }
        ) -join ' | '

        # One result and one CSV row per matching file. OriginalPrompt is the
        # complete extracted positive prompt and is never shortened.
        $fileResults += [pscustomobject]@{
            File                   = $file
            TextChunkCount         = $metadataEntries.Count
            PromptLength           = $promptLength
            WorkflowLength         = $workflowLength
            OriginalPrompt         = $promptExtraction.OriginalPrompt
            PromptExtractionSource = $promptExtraction.ExtractionSource
            Matches                = $matches
        }

        $csvRows += [pscustomobject]@{
            FileName                = $file.Name
            FullPath                = $file.FullName
            RelativePath            = $relativePath
            FileSizeBytes           = $file.Length
            LastWriteTime           = $file.LastWriteTime
            TextChunkCount          = $metadataEntries.Count
            PromptJsonLength        = $promptLength
            WorkflowJsonLength      = $workflowLength
            MatchCount              = $matches.Count
            MatchedFields           = ($matchedFields -join '; ')
            OriginalPrompt          = $promptExtraction.OriginalPrompt
            PromptExtractionSource  = $promptExtraction.ExtractionSource
            PositivePromptTextCount = $promptExtraction.PositiveTextCount
            PromptCandidateCount    = $promptExtraction.CandidateTextCount
            PromptParseNotes        = $promptExtraction.ParseNotes
            MatchExcerpts           = $combinedExcerpts
        }
    }
}

Write-Progress `
    -Activity 'Searching ComfyUI PNG metadata' `
    -Completed

# ---------------------------------------------------------------------------
# Summary and diagnostics.
# ---------------------------------------------------------------------------

Write-Host ''

$summary = (
    (
        'Scan complete: {0:N0} file(s) examined; ' +
        '{1:N0} matching file(s); ' +
        '{2:N0} matching metadata field(s).'
    ) -f
    $pngFiles.Count,
    $fileResults.Count,
    $totalMatchedFields
)

Write-Host $summary -ForegroundColor Cyan

if ($enumerationErrors.Count -gt 0) {
    Write-Warning (
        (
            '{0:N0} directory enumeration error(s) occurred.'
        ) -f $enumerationErrors.Count
    )
}

if ($readErrors.Count -gt 0) {
    Write-Warning (
        (
            '{0:N0} PNG file(s) could not be read.'
        ) -f $readErrors.Count
    )

    Write-Host ''
    Write-Host (
        'First {0:N0} read error(s):' -f
        [Math]::Min(
            $MaximumDisplayedErrors,
            $readErrors.Count
        )
    ) -ForegroundColor Yellow

    $readErrors |
        Select-Object -First $MaximumDisplayedErrors |
        ForEach-Object {
            Write-Host "  File : $($_.FullPath)" -ForegroundColor Yellow
            Write-Host "  Error: $($_.Error)" -ForegroundColor DarkYellow
            Write-Host ''
        }
}

if ($fileResults.Count -eq 0) {
    Write-Host (
        "No PNG metadata matched '$SearchString'."
    ) -ForegroundColor Yellow

    exit 0
}

# ---------------------------------------------------------------------------
# Display matching files.
# ---------------------------------------------------------------------------

$resultNumber = 0

foreach ($result in $fileResults) {
    $resultNumber++

    Write-Host ''

    Write-Host (
        '[{0}] {1}' -f
        $resultNumber,
        $result.File.Name
    ) -ForegroundColor Green

    Write-Host "Path: $($result.File.FullName)"
    Write-Host (
        'File size: {0:N0} bytes' -f
        $result.File.Length
    )
    Write-Host (
        "PNG text fields extracted: " +
        $result.TextChunkCount
    )
    Write-Host (
        "Prompt JSON length: " +
        $result.PromptLength
    )
    Write-Host (
        "Workflow JSON length: " +
        $result.WorkflowLength
    )

    Write-Host (
        "Original prompt length: " +
        $result.OriginalPrompt.Length
    )

    Write-Host (
        "Prompt extraction source: " +
        $result.PromptExtractionSource
    )

    foreach ($match in $result.Matches) {
        Write-Host (
            '  Match: {0} ({1}, {2:N0} characters)' -f
            $match.Keyword,
            $match.ChunkType,
            $match.Length
        ) -ForegroundColor Cyan

        if (-not [string]::IsNullOrWhiteSpace(
            $match.Excerpt
        )) {
            Write-Host "    $($match.Excerpt)"
        }
    }
}

# ---------------------------------------------------------------------------
# Optional CSV export.
# ---------------------------------------------------------------------------

$saveCsv =
    -not [string]::IsNullOrWhiteSpace($CsvPath)

if (-not $saveCsv) {
    $saveAnswer = Read-Host `
        "`nSave matching metadata fields to CSV? (Y/N)"

    $saveCsv = $saveAnswer -match '^(?i:y|yes)$'
}

if ($saveCsv) {
    if ([string]::IsNullOrWhiteSpace($CsvPath)) {
        $defaultCsvPath = Join-Path `
            ([Environment]::GetFolderPath('Desktop')) `
            'ComfyUI_Metadata_Search_Results.csv'

        $enteredCsvPath = Read-Host (
            "Enter the CSV path (default: $defaultCsvPath)"
        )

        $CsvPath = if ([string]::IsNullOrWhiteSpace(
            $enteredCsvPath
        )) {
            $defaultCsvPath
        }
        else {
            $enteredCsvPath.Trim().Trim('"')
        }
    }

    if (Test-Path -LiteralPath $CsvPath -PathType Container) {
        $CsvPath = Join-Path `
            $CsvPath `
            'ComfyUI_Metadata_Search_Results.csv'
    }
    elseif ([string]::IsNullOrWhiteSpace(
        [System.IO.Path]::GetDirectoryName($CsvPath)
    )) {
        $CsvPath = Join-Path `
            ([Environment]::GetFolderPath('Desktop')) `
            $CsvPath
    }

    if ([System.IO.Path]::GetExtension($CsvPath) -ine '.csv') {
        $CsvPath += '.csv'
    }

    $csvDirectory = Split-Path -Parent $CsvPath

    if (-not [string]::IsNullOrWhiteSpace($csvDirectory) -and
        -not (Test-Path -LiteralPath $csvDirectory -PathType Container)) {
        New-Item `
            -ItemType Directory `
            -Path $csvDirectory `
            -Force | Out-Null
    }

    $deduplicatedRowsByPath = @{}

    foreach ($row in $csvRows) {
        $pathKey = $row.FullPath.ToLowerInvariant()

        if (-not $deduplicatedRowsByPath.ContainsKey($pathKey)) {
            $deduplicatedRowsByPath[$pathKey] = $row
        }
    }

    $deduplicatedCsvRows = @(
        $deduplicatedRowsByPath.Values |
        Sort-Object FullPath
    )

    $deduplicatedCsvRows |
        Export-Csv `
            -LiteralPath $CsvPath `
            -NoTypeInformation `
            -Encoding UTF8

    Write-Host (
        'CSV saved to: {0} ({1:N0} unique file row(s))' -f
        $CsvPath,
        $deduplicatedCsvRows.Count
    ) -ForegroundColor Green
}
