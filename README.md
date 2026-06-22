# EXIF-Metadata-PowerShell-Search
PowerShell on Windows deep EXIF search (string + two regex modes) across an entire photo/render file tree.

.SYNOPSIS
    Recursively searches ComfyUI PNG metadata without ExifTool.

    Much better than calling ExifTool, then scraping the output.
    Or worse, trying to read the massive blobs of EXIF data output.
    This is all OS-native calls.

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

.USE CASE
    Any file tree, repo, etc. with large amounts of files, and you need to search
    across 100s or 1000s of renders/photo/movie/anything with EXIF.

    Tested with a 10 subfolder /output folder for ComfyUI with >12K PNG files.
    Works well, especially on fast storage like NVMe/m.2 or arrays thereof.
    4x Samsung 990 Pro RAID 5 m.2 array on a dedicate PCIe card was the test storage.
    Ready to go for any Windows/CIFS file system to 100K of files easily.
    Easy to tweak for Linux or any non-CIFS repo (like Minio). 

    Should work on anything with extended EXIF data in the files.
    Render output, photo file trees/shared, movies repos, etc. 
    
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
