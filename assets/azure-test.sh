# Loaded from the per-run asset snapshot. No dependencies beyond curl and awk.
show_regions() {
    printf 'Azure test regions (availability depends on AzureSpeed):\n'
    awk -F '\t' '{printf "  %2d  %-24s %s\n",NR,$2,$1}' "$assets/azure-regions.tsv"
}
select_region() {
    if [ -z "$region" ];then
        [ -t 0 ] || die 'Use --azure-test --region NAME. Use --list-regions to see choices.'
        show_regions
        printf 'Region code or number [southindia]: '
        IFS= read -r region || die 'Region selection was cancelled.'
        [ -n "$region" ] || region=southindia
    fi
    region=$(printf '%s' "$region" | tr '[:upper:]' '[:lower:]')
    if integer "$region";then region=$(awk -F '\t' -v n="$region" 'NR==n {print $1}' "$assets/azure-regions.tsv");fi
    [[ "$region" =~ ^[a-z0-9]+$ ]] || die 'Unknown region. Use --list-regions to see choices.'
    region_name=$(awk -F '\t' -v r="$region" '$1==r {print $2}' "$assets/azure-regions.tsv")
    [ -n "$region_name" ] || die 'Unknown region. Use --list-regions to see choices.'
}
create_azure_test_url() {
    [ -z "$url_file" ] && [ "$public_blob" -eq 0 ] || die 'Use --azure-test on its own, without --url-file or --public-blob.'
    [ "$expected" -eq 0 ] || [ "$expected" -eq 104857600 ] || die 'AzureSpeed provides a 104.86 MB file. Omit --size-mb and --expected-bytes for this mode.'
    select_region
    command -v curl >/dev/null 2>&1 || die 'Creating test links requires curl. Install curl or use a supplied SAS URL with --url-file.'
    terminal_status 'Preparing Azure test file...'
    if ! http_code=$(curl -q --silent --show-error --proto '=https' --connect-timeout 10 --max-time 30 --max-filesize 16384 \
        --output "$scratch/sas-response.json" --write-out '%{http_code}' \
        "https://www.azurespeed.com/api/sas?regionName=$region&blobName=100MB.bin&operation=download" 2>"$scratch/url-error.txt");then
        die 'Could not reach AzureSpeed to create a test link. Retry or use your own SAS URL.'
    fi
    [ "$http_code" = 200 ] || die 'AzureSpeed could not provide a test link. Retry later or select another region.'
    url=$(awk -v region="$region" -f "$assets/azure-test-url.awk" "$scratch/sas-response.json") || die 'AzureSpeed returned an unexpected test link. Retry or use your own SAS URL.'
    # HEAD verifies existence and size; it does not download the file body.
    if ! http_code=$(printf 'url = "%s"\n' "$url" | curl -q --config - --silent --show-error --proto '=https' \
        --head --connect-timeout 10 --max-time 20 --dump-header "$scratch/blob-headers.txt" \
        --output /dev/null --write-out '%{http_code}' 2>"$scratch/url-error.txt");then
        die 'Could not verify the regional test file. Retry or select another region.'
    fi
    [ "$http_code" = 200 ] || die 'The regional test file is unavailable. Retry or select another region.'
    actual_size=$(awk 'tolower($1)=="content-length:" {gsub(/\r/,"",$2);size=$2} END{print size}' "$scratch/blob-headers.txt")
    [ "$actual_size" = 104857600 ] || die 'The test file size has changed. Use your own SAS URL until the regional test catalog is updated.'
    expected=104857600;source_mode=azure_speed_test
    clear_progress
}
