package Koha::Plugin::Com::CirriusImpact;

# Add plugins directory to @INC to ensure SMS::Send drivers can be found
BEGIN {
    use File::Basename;
    use Cwd qw(abs_path);
    # Get the plugins directory (parent of Koha/Plugin/Com/CirriusImpact)
    # File is at: plugins/Koha/Plugin/Com/CirriusImpact.pm
    # We need: plugins/
    my $plugin_file = __FILE__;
    my $plugin_dir = dirname(dirname(dirname(dirname(abs_path($plugin_file)))));
    # Add to @INC if not already present
    unshift @INC, $plugin_dir unless grep { $_ eq $plugin_dir } @INC;
}

use Modern::Perl;
use Koha::Database;
use Koha::Patrons;
use Koha::Libraries;

use Koha::Biblios;
use Koha::Items;
use Koha::Checkouts;
use Koha::Old::Checkouts;
use Koha::Holds;
use Koha::Old::Holds;
use Template;
use base qw(Koha::Plugins::Base);

use Koha::DateUtils qw(dt_from_string);
# use Koha::Issues;

use C4::Auth;
use C4::Context;
use C4::Log qw(logaction);
use Koha::DateUtils qw(dt_from_string);

use Data::Dumper;
use DateTime;
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use File::Temp qw(tempdir tempfile);
use List::Util qw(any);
use Scalar::Util qw(blessed);
use Koha::Encryption;
use Koha::Logger;
use Mojo::JSON qw(encode_json decode_json);
use Net::SFTP::Foreign;
use POSIX;
use Try::Tiny;
use CGI qw(-utf8);
use YAML::XS qw(Load);

# Keep purely numeric segments: Koha's plugin version compare splits on
# [.+:~-] and int()s each part, so suffixes like "-dev" emit warnings.
our $VERSION = "1.3.16";
our $MINIMUM_VERSION = "24.05";

our $metadata = {
    name            => 'CI Management Services - CirriusImpact',
    author          => 'Terry Rossio',
    date_authored   => '2025-08-12',
    date_updated    => '2026-12-11',
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     => 'Plugin to forward messages to CirriusImpact for processing and sending',
};

our $instance = C4::Context->config('database'); $instance =~ s/koha_//;
our $default_archive_dir = $ENV{CirriusImpact_ARCHIVE_PATH} || "/var/lib/koha/$instance/CirriusImpact_archive";

sub _ci_render_tt {
    my ($s, $vars) = @_;
    return '' unless defined $s && length $s;
    my $tt = Template->new({ ENCODING => 'utf8' });
    my $out = '';
    $tt->process(\$s, $vars, \$out) or return '';
    return $out;
}

# Map Koha borrower/notice lang tags → CirriusImpact eng|spa|fre.
# Koha TranslateNotices uses IETF tags (es-ES, fr-CA); Notification Processor LANGUAGE_ALLOWED expects eng/spa/fre.
sub _ci_normalize_language {
    my ($raw) = @_;
    my $lang = defined $raw ? lc($raw) : '';
    $lang =~ s/^\s+|\s+$//g;
    return 'eng' if $lang eq '' || $lang eq 'default' || $lang eq 'eng' || $lang eq 'en' || $lang =~ /^en[-_]/;

    return 'spa' if $lang eq 'spa' || $lang eq 'es' || $lang eq 'spanish' || $lang =~ /^es[-_]/;
    return 'fre' if $lang eq 'fre' || $lang eq 'fra' || $lang eq 'fr' || $lang eq 'french' || $lang =~ /^fr[-_]/;

    # Unknown tag — pass through lowercased so TEXT_LANGUAGE_ALLOWED aliases can still match
    return $lang;
}

sub new {
    my ($class, $args) = @_;
    $args->{'metadata'}            = $metadata;
    $args->{'metadata'}->{'class'} = $class;
    my $self = $class->SUPER::new($args);
    return $self;
}

our $default_bootstrap_api_url = 'https://configportal.cgsis.com/koha-bootstrap/v1/claim';

# Loopback addresses are the claim service talking to a portal on the same
# machine. They are never a library-facing claim URL.
sub _ci_public_bootstrap_url {
    my ( $self, @candidates ) = @_;
    for my $url (@candidates) {
        next unless defined $url;
        $url =~ s/^\s+|\s+$//g;
        next unless length $url;
        next if $url =~ m{\Ahttps?://(?:127\.0\.0\.1|localhost|\[::1\])(?:[:/]|\z)}i;
        return $url;
    }
    return $default_bootstrap_api_url;
}

# Unset means on. An explicit 0 from Save or claim leaves the column empty.
sub _ci_include_messagetext_enabled {
    my ($self) = @_;
    my $v = $self->retrieve_data('include_messagetext');
    return 1 if !defined $v || $v eq '';
    return $v ? 1 : 0;
}

sub configure {
    my ($self, $args) = @_;
    my $cgi = $self->{'cgi'};

    my $claim_message;
    my $claim_error;

    my $mutating = $cgi->param('claim')
      || $cgi->param('save')
      || $cgi->param('install_templates')
      || $cgi->param('remove_templates');
    if ( $mutating && !$self->_ci_mutating_request_ok($cgi) ) {
        $claim_error = 'The form was not accepted. Reload the configuration page and submit it again.';
    }
    elsif ( $cgi->param('download_notice_review') ) {
        $self->_ci_download_notice_review($cgi);
        return;
    }
    elsif ( $cgi->param('claim') ) {
        my ( $ok, $msg ) = $self->_ci_claim_bootstrap($cgi);
        if ($ok) {
            $claim_message = $msg;
        } else {
            $claim_error = $msg;
        }
    }
    elsif ( $cgi->param('install_templates') ) {
        my ( $ok, $msg, $log ) = $self->_ci_configure_install_templates($cgi);
        my $template = $self->get_template({ file => 'configure.tt' });
        $template->param( $self->_ci_configure_template_params(
            claim_message          => $ok ? $msg : undef,
            claim_error            => $ok ? undef : $msg,
            install_templates_log  => $log,
        ) );
        $self->output_html($template->output());
        return;
    }
    elsif ( $cgi->param('remove_templates') ) {
        my ( $ok, $msg, $log ) = $self->_ci_configure_remove_templates($cgi);
        my $template = $self->get_template({ file => 'configure.tt' });
        $template->param( $self->_ci_configure_template_params(
            claim_message          => $ok ? $msg : undef,
            claim_error            => $ok ? undef : $msg,
            install_templates_log  => $log,
        ) );
        $self->output_html($template->output());
        return;
    }
    elsif ( $cgi->param('save') ) {
        $self->_ci_ensure_branch_services_migrated;
        my $consortia_mode = $self->retrieve_data('consortia_mode') // 'shared';
        my ( $branch_services, $enabled_branches, $branch_to_library, $member_services );
        if ( $consortia_mode eq 'independent' ) {
            ( $branch_services, $enabled_branches, $branch_to_library, $member_services )
              = $self->_ci_type2_services_from_cgi($cgi);
        }
        else {
            ( $branch_services, $enabled_branches ) = $self->_ci_branch_services_from_cgi($cgi);
        }
        my $include_messagetext = scalar $cgi->param('include_messagetext');
        my $any_sms      = $self->_ci_any_branch_service( $branch_services, 'sms' );
        my $any_outbound = $self->_ci_any_branch_service( $branch_services, 'outbound' );
        my $new_password = scalar $cgi->param('password');
        my %save = (
            host                               => scalar $cgi->param('host'),
            username                           => scalar $cgi->param('username'),
            archive_dir                        => scalar $cgi->param('archive_dir'),
            archive_retention_days             => $self->_ci_archive_retention_days( scalar $cgi->param('archive_retention_days') ),
            sftp_port                          => $self->_ci_sftp_port( scalar $cgi->param('sftp_port') ),
            sftp_host_key                      => scalar $cgi->param('sftp_host_key'),
            sftp_identity_file                 => scalar $cgi->param('sftp_identity_file'),
            skip_odue_if_other_if_sms_or_email => scalar $cgi->param('skip_odue_if_other_if_sms_or_email'),
            enable_phone                       => $any_outbound ? 1 : 0,
            enable_sms                         => $any_sms ? 1 : 0,
            enable_email                       => 0,
            enable_whatsapp                    => 0,
            include_messagetext                => $include_messagetext ? 1 : 0,
            production_data                    => scalar $cgi,
            section_order                      => scalar $cgi->param('section_order') || 'message_type,patron,items,call,sms,message',
            enabled_branches                   => $enabled_branches,
            branch_services                    => $branch_services,
            bootstrap_api_url                  => $self->_ci_public_bootstrap_url(
                scalar $cgi->param('bootstrap_api_url'),
                $self->retrieve_data('bootstrap_api_url'),
            ),
            bootstrap_library_id               => scalar $cgi->param('bootstrap_library_id')
              || $self->retrieve_data('bootstrap_library_id'),
        );
        if ( defined $branch_to_library ) {
            $save{branch_to_library} = $branch_to_library;
        }
        if ( defined $member_services ) {
            $save{member_services} = $member_services;
        }
        # Blank password keeps the stored secret. The field is not filled from the database.
        if ( defined $new_password && $new_password ne '' ) {
            $save{password} = $new_password;
        }
        my $stored = eval { $self->store_data(\%save); 1 };
        unless ($stored) {
            my $err = $@ // 'Settings could not be saved.';
            $err =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*$//;
            my $template = $self->get_template({ file => 'configure.tt' });
            $template->param( $self->_ci_configure_template_params(
                claim_error => $err,
            ) );
            $self->output_html($template->output());
            return;
        }
        my ( $sync_ok, $sync_msg ) = $self->_ci_sync_branches_to_portal(
            $enabled_branches, $branch_services, $branch_to_library, $member_services
        );
        unless ($sync_ok) {
            my $template = $self->get_template({ file => 'configure.tt' });
            $template->param( $self->_ci_configure_template_params(
                claim_message => 'Settings saved on this Koha server.',
                claim_error   => $sync_msg,
            ) );
            $self->output_html($template->output());
            return;
        }
        $self->go_home();
        return;
    }

    $self->_ci_ensure_branch_services_migrated;
    my $template = $self->get_template({ file => 'configure.tt' });
    $template->param( $self->_ci_configure_template_params(
        claim_message => $claim_message,
        claim_error   => $claim_error,
    ) );
    $self->output_html($template->output());
}

sub _ci_merge_template_review_labels {
    my ( $self, @labels ) = @_;
    my %seen;
    my @all = grep { length && !$seen{$_}++ } (
        split( /,/, $self->retrieve_data('template_upgrade_customized') // '' ),
        @labels,
    );
    $self->store_data({
        template_upgrade_version    => $VERSION,
        template_upgrade_customized => join( ',', @all ),
    });
    return;
}

sub _ci_template_upgrade_review_rows {
    my ($self) = @_;
    my @labels = grep { length } split /,/, ( $self->retrieve_data('template_upgrade_customized') // '' );
    my @rows;
    my $ok = eval {
        require Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates;
        for my $label (@labels) {
            push @rows, {
                label => Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates::review_label_text($label),
            };
        }
        1;
    };
    return \@rows if $ok && @rows;
    return [ map { { label => $_ } } @labels ];
}

# Download an HTML comparison of notices the upgrade left in place.
sub _ci_download_notice_review {
    my ( $self, $cgi ) = @_;
    my @labels = grep { length } split /,/, ( $self->retrieve_data('template_upgrade_customized') // '' );
    my $html = eval {
        require Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates;
        Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates::build_review_document(
            labels => \@labels,
        );
    };
    if ( $@ || !defined $html ) {
        my $err = $@ // 'Unknown error';
        $err =~ s/&/&amp;/g;
        $err =~ s/</&lt;/g;
        $err =~ s/>/&gt;/g;
        $html = '<!DOCTYPE html><html><head><meta charset="utf-8"></head><body><p>The comparison could not be built. '
          . $err . '</p></body></html>';
    }
    print $cgi->header(
        -type       => 'text/html',
        -charset    => 'UTF-8',
        -attachment => 'cirriusimpact-notice-comparison.html',
    );
    print $html;
    return;
}

# Configure → Install notice templates.
# Two choices: what to write (CI templates or Library Existing) and where
# (system default, branches enabled in Branch services, or named branchcodes).
# Older forms that only send install_mode still map to Library Existing for
# the two consortia values, and to CI templates or Library Existing at system default.
sub _ci_notice_install_request {
    my ( $self, $cgi ) = @_;

    my $content = scalar $cgi->param('install_content') // '';
    my $scope   = scalar $cgi->param('install_scope') // '';
    if ( $content !~ /^(ci-templates|existing)\z/ || $scope !~ /^(system|plugin|branches)\z/ ) {
        my $mode = scalar $cgi->param('install_mode') // '';
        if ( $mode eq 'defaults' ) {
            $content = 'existing';
            $scope   = 'system';
        }
        elsif ( $mode eq 'consortia-from-plugin' ) {
            $content = 'existing';
            $scope   = 'plugin';
        }
        elsif ( $mode eq 'consortia-branch' ) {
            $content = 'existing';
            $scope   = 'branches';
        }
        else {
            $content = 'ci-templates';
            $scope   = 'system';
        }
    }

    my @services;
    push @services, 'sms'   if scalar $cgi->param('install_svc_sms');
    push @services, 'phone' if scalar $cgi->param('install_svc_phone');
    @services = ( 'sms', 'phone' ) unless @services;

    my @languages;
    push @languages, 'default' if scalar $cgi->param('install_lang_default');
    push @languages, 'en'      if scalar $cgi->param('install_lang_en');
    push @languages, 'es-ES'   if scalar $cgi->param('install_lang_es');
    push @languages, 'fr-CA'   if scalar $cgi->param('install_lang_fr');
    @languages = ( 'default', 'en', 'es-ES', 'fr-CA' ) unless @languages;

    my $default_language = scalar $cgi->param('install_default_language') // 'en';
    $default_language = 'en' unless $default_language =~ /^(en|es-ES|fr-CA|eng|spa|fre)\z/;

    my @branches;
    if ( $scope eq 'branches' ) {
        my $raw = scalar $cgi->param('install_consortia_branches') // '';
        for my $b ( split /,/, $raw ) {
            $b =~ s/^\s+|\s+$//g;
            push @branches, $b if length $b;
        }
        my @multi = $cgi->param('install_branch');
        for my $b (@multi) {
            next unless defined $b;
            $b =~ s/^\s+|\s+$//g;
            push @branches, $b if length $b;
        }
        {
            my %seen;
            @branches = grep { !$seen{$_}++ } @branches;
        }
        unless (@branches) {
            return { error => 'Select or enter at least one Koha branchcode.' };
        }
    }

    my $canned = $content eq 'ci-templates' ? 1 : 0;
    return {
        run => {
            defaults              => ( $scope eq 'system' && !$canned ) ? 1 : 0,
            ci_templates          => ( $scope eq 'system' && $canned ) ? 1 : 0,
            consortia_from_plugin => ( $scope eq 'plugin' ) ? 1 : 0,
            consortia_branches    => \@branches,
            consortia_canned      => ( $scope ne 'system' && $canned ) ? 1 : 0,
            services              => \@services,
            languages             => \@languages,
            default_language      => $default_language,
            plugin                => $self,
        },
    };
}

# POST/GET from Configure → Install notice templates section.
sub _ci_configure_install_templates {
    my ( $self, $cgi ) = @_;

    unless ( scalar $cgi->param('install_templates_confirm') ) {
        return ( 0, 'Confirm the overwrite checkbox before installing templates.', '' );
    }

    my $request = $self->_ci_notice_install_request($cgi);
    if ( $request->{error} ) {
        return ( 0, $request->{error}, '' );
    }
    my %run = %{ $request->{run} };

    my $result = eval {
        require Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates;
        Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates::run(%run);
    };
    if ($@) {
        return ( 0, "Template installer failed to load: $@", '' );
    }
    unless ( $result && ref $result eq 'HASH' ) {
        return ( 0, 'Template installer returned no result.', '' );
    }
    if ( $result->{ok} ) {
        my $msg = "Installed/updated $result->{count} notice template row(s).";
        my @flagged = @{ $result->{incompatible} || [] };
        if (@flagged) {
            $self->_ci_merge_template_review_labels(@flagged);
            $msg .= ' ' . scalar(@flagged)
              . ' notice(s) were left unchanged because their wording will not include every item. Download the comparison on this page to see what would be sent.';
        }
        return ( 1, $msg, $result->{log} // '' );
    }
    return ( 0, ( $result->{error} || 'Template install failed.' ), $result->{log} // '' );
}

# Configure UI: remove/revert CirriusImpact notice templates (undo wrap or delete CODE-CI).
sub _ci_configure_remove_templates {
    my ( $self, $cgi ) = @_;

    unless ( scalar $cgi->param('remove_templates_confirm') ) {
        return ( 0, 'Confirm the remove/revert checkbox before continuing.', '' );
    }

    my $request = $self->_ci_notice_install_request($cgi);
    if ( $request->{error} ) {
        return ( 0, $request->{error}, '' );
    }
    my %run = %{ $request->{run} };

    my $result = eval {
        require Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates;
        Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates::run_remove(%run);
    };
    if ($@) {
        return ( 0, "Template remover failed to load: $@", '' );
    }
    unless ( $result && ref $result eq 'HASH' ) {
        return ( 0, 'Template remover returned no result.', '' );
    }
    if ( $result->{ok} ) {
        my $msg = "Removed/reverted $result->{count} notice template row(s).";
        return ( 1, $msg, $result->{log} // '' );
    }
    return ( 0, ( $result->{error} || 'Template remove/revert failed.' ), $result->{log} // '' );
}

# POST library_id + token to public bootstrap claim API; apply SFTP + features.
sub _ci_claim_bootstrap {
    my ( $self, $cgi ) = @_;

    my $api_url = $self->_ci_public_bootstrap_url(
        scalar $cgi->param('bootstrap_api_url'),
        $self->retrieve_data('bootstrap_api_url'),
    );

    my $library_id = scalar $cgi->param('bootstrap_library_id');
    $library_id = $library_id // '';
    $library_id =~ s/^\s+|\s+$//g;

    my $token = scalar $cgi->param('bootstrap_token');
    $token = $token // '';
    $token =~ s/^\s+|\s+$//g;

    return ( 0, 'Bootstrap API URL is required.' ) unless length $api_url;
    return ( 0, 'Library ID is required.' )         unless length $library_id;
    return ( 0, 'Install token is required.' )      unless length $token;

    # Persist URL + library id even if claim fails (operator convenience)
    $self->store_data({
        bootstrap_api_url    => $api_url,
        bootstrap_library_id => $library_id,
    });

    my $payload = encode_json({
        library_id => $library_id,
        token      => $token,
    });

    my ( $code, $body, $err ) = $self->_ci_http_post_json( $api_url, $payload );
    if ($err) {
        return ( 0, "Claim request failed: $err" );
    }
    if ( !defined $code || $code !~ /^\d+$/ ) {
        return ( 0, 'Claim request failed: no HTTP status' );
    }
    if ( $code == 401 ) {
        return ( 0, 'Invalid or expired install token.' );
    }
    if ( $code == 429 ) {
        return ( 0, 'Too many claim attempts; try again later.' );
    }
    if ( $code < 200 || $code >= 300 ) {
        my $detail = '';
        try {
            my $j = decode_json( $body // '{}' );
            $detail = $j->{error} if ref($j) eq 'HASH' && $j->{error};
        } catch { };
        return ( 0, "Claim failed (HTTP $code)" . ( $detail ? ": $detail" : '' ) );
    }

    my $data;
    my $json_err;
    try {
        $data = decode_json( $body // '{}' );
    } catch {
        $json_err = $_;
    };
    return ( 0, 'Claim response was not valid JSON.' )
      if $json_err || ref($data) ne 'HASH';

    my $host = $data->{host} // '';
    my $user = $data->{username} // '';
    return ( 0, 'Claim response missing host or username.' )
      unless length($host) && length($user);

    my $now = POSIX::strftime( '%Y-%m-%d %H:%M:%S', gmtime() );
    my $consortia_mode = $data->{consortia_mode} // 'shared';
    $consortia_mode = 'independent' if $consortia_mode eq 'independent';
    $consortia_mode = 'shared' unless $consortia_mode eq 'independent';
    my $include_messagetext = $data->{include_messagetext} ? 1 : 0;
    my %to_store = (
        host                 => $host,
        username             => $user,
        password             => defined $data->{password} ? $data->{password} : '',
        enable_sms           => $data->{enable_sms}           ? 1 : 0,
        enable_phone         => $data->{enable_phone}         ? 1 : 0,
        enable_email         => 0,
        enable_whatsapp      => 0,
        include_messagetext  => $include_messagetext,
        consortia_mode       => $consortia_mode,
        bootstrap_api_url    => $api_url,
        bootstrap_library_id => $data->{library_id} || $library_id,
        bootstrap_claimed_at => $now,
    );
    if ( defined $data->{sync_token} && length $data->{sync_token} ) {
        $to_store{bootstrap_sync_token} = $data->{sync_token};
    }
    if ( exists $data->{enabled_branches} ) {
        $to_store{enabled_branches} = $data->{enabled_branches} // '';
    }
    if ( exists $data->{branch_services} && defined $data->{branch_services} ) {
        my $bs = $data->{branch_services};
        if ( ref($bs) eq 'HASH' ) {
            $to_store{branch_services} = encode_json( $self->_ci_normalize_branch_services($bs) );
        }
        elsif ( !ref($bs) && length($bs) ) {
            try {
                my $parsed = decode_json($bs);
                $to_store{branch_services} = encode_json( $self->_ci_normalize_branch_services($parsed) )
                  if ref($parsed) eq 'HASH';
            } catch { };
        }
    }
    if ( exists $data->{enable_cixl} ) {
        $to_store{enable_cixl} = $data->{enable_cixl} ? 1 : 0;
    }
    if ( exists $data->{member_catalog} && defined $data->{member_catalog} ) {
        my $cat = $data->{member_catalog};
        if ( ref($cat) eq 'ARRAY' ) {
            $to_store{member_catalog} = encode_json($cat);
        }
        elsif ( !ref($cat) && length($cat) ) {
            $to_store{member_catalog} = $cat;
        }
    }
    if ( exists $data->{branch_to_library} && defined $data->{branch_to_library} ) {
        my $bm = $data->{branch_to_library};
        if ( ref($bm) eq 'HASH' ) {
            $to_store{branch_to_library} = encode_json($bm);
        }
        elsif ( !ref($bm) && length($bm) ) {
            $to_store{branch_to_library} = $bm;
        }
    }
    $self->store_data( \%to_store );
    $self->_ci_ensure_branch_services_migrated;

    return ( 1, "Claim successful for library '" . ( $data->{library_id} || $library_id ) . "'. Connection and features updated." );
}

# Push enabled_branches + branch_services (+ Type 2 maps) to Configuration Portal.
sub _ci_sync_branches_to_portal {
    my ( $self, $enabled_branches, $branch_services, $branch_to_library, $member_services ) = @_;

    my $library_id = $self->retrieve_data('bootstrap_library_id') // '';
    my $sync_token = $self->retrieve_data('bootstrap_sync_token') // '';
    my $api_url    = $self->retrieve_data('bootstrap_api_url') || $default_bootstrap_api_url;

    unless ( length $library_id && length $sync_token ) {
        return (
            0,
            'Branch choices were saved here, but not sent to the Configuration Portal '
              . '(claim/re-claim first to obtain a sync token).'
        );
    }

    my $sync_url = $api_url;
    $sync_url =~ s{/*\z}{};
    if ( $sync_url =~ m{/v1/claim\z} ) {
        $sync_url =~ s{/v1/claim\z}{/v1/sync-branches};
    }
    else {
        $sync_url .= '/v1/sync-branches';
    }

    my $payload_hash = {
        library_id       => $library_id,
        sync_token       => $sync_token,
        enabled_branches => defined $enabled_branches ? $enabled_branches : '',
    };
    if ( defined $branch_services && length $branch_services ) {
        $payload_hash->{branch_services} = $branch_services;
    }
    if ( defined $branch_to_library && length $branch_to_library ) {
        $payload_hash->{branch_to_library} = $branch_to_library;
    }
    if ( defined $member_services && length $member_services ) {
        $payload_hash->{member_services} = $member_services;
    }
    my $payload = encode_json($payload_hash);

    my ( $code, $body, $err ) = $self->_ci_http_post_json( $sync_url, $payload );
    if ($err) {
        return ( 0, "Portal branch sync failed: $err" );
    }
    if ( !defined $code || $code < 200 || $code >= 300 ) {
        my $detail = '';
        try {
            my $j = decode_json( $body // '{}' );
            $detail = $j->{error} if ref($j) eq 'HASH' && $j->{error};
        } catch { };
        return ( 0, "Portal branch sync failed (HTTP " . ( $code // '?' ) . ")"
          . ( $detail ? ": $detail" : '' ) );
    }
    return ( 1, 'Branch choices synced to Configuration Portal.' );
}

sub _ci_http_post_json {
    my ( $self, $url, $json_body ) = @_;

    try {
        require HTTP::Tiny;
        my $http = HTTP::Tiny->new(
            timeout         => 30,
            verify_SSL      => 1,
            default_headers => {
                'Content-Type' => 'application/json',
                'Accept'       => 'application/json',
            },
        );
        my $res = $http->request(
            'POST', $url,
            { content => $json_body }
        );
        return ( $res->{status}, $res->{content}, undef );
    } catch {
        my $http_tiny_err = $_;
        try {
            require LWP::UserAgent;
            require HTTP::Request;
            my $ua = LWP::UserAgent->new( timeout => 30, agent => 'CirriusImpact-Koha-Plugin/1.3' );
            my $req = HTTP::Request->new( POST => $url );
            $req->header( 'Content-Type' => 'application/json' );
            $req->header( 'Accept'       => 'application/json' );
            $req->content($json_body);
            my $res = $ua->request($req);
            return ( $res->code, $res->decoded_content, undef );
        } catch {
            return ( undef, undef, "HTTP client unavailable ($http_tiny_err / $_)" );
        };
    };
}

# List Koha libraries for Configure service matrix (branchcode + sms/cixl/outbound).
# Strict opt-in: new/unknown branches default all services OFF.
sub _ci_libraries_for_configure {
    my ($self) = @_;
    $self->_ci_ensure_branch_services_migrated;
    my $services = $self->_ci_branch_services;

    my @libraries;
    try {
        my $rs = Koha::Libraries->search( {}, { order_by => ['branchname'] } );
        while ( my $lib = $rs->next ) {
            my $code = $lib->branchcode // next;
            my $svc  = $services->{$code} || {};
            push @libraries, {
                branchcode => $code,
                branchname => $lib->branchname // $code,
                sms        => $svc->{sms}      ? 1 : 0,
                cixl       => $svc->{cixl}     ? 1 : 0,
                outbound   => $svc->{outbound} ? 1 : 0,
                enabled    => ( $svc->{sms} || $svc->{cixl} || $svc->{outbound} ) ? 1 : 0,
            };
        }
    } catch {
        warn "CirriusImpact: failed to load libraries for configure: $_\n";
    };
    return \@libraries;
}

# Normalize a branch_services hash: CIXL requires SMS; coerce to 0/1.
sub _ci_normalize_branch_services {
    my ( $self, $raw ) = @_;
    return {} unless ref($raw) eq 'HASH';
    my %out;
    for my $code ( keys %$raw ) {
        next unless defined $code && length $code;
        my $svc = $raw->{$code};
        next unless ref($svc) eq 'HASH';
        my $sms      = $svc->{sms}      ? 1 : 0;
        my $outbound = $svc->{outbound} ? 1 : 0;
        my $cixl     = ( $sms && $svc->{cixl} ) ? 1 : 0;
        next unless $sms || $outbound || $cixl;
        $out{$code} = { sms => $sms, cixl => $cixl, outbound => $outbound };
    }
    return \%out;
}

# Parse stored branch_services JSON into a hashref (may be empty).
sub _ci_branch_services {
    my ($self) = @_;
    my $raw = $self->retrieve_data('branch_services');
    return {} unless defined $raw && length $raw;
    my $parsed;
    try {
        $parsed = decode_json($raw);
    } catch {
        warn "CirriusImpact: invalid branch_services JSON: $_\n";
    };
    return {} unless ref($parsed) eq 'HASH';
    return $self->_ci_normalize_branch_services($parsed);
}

# True if any branch has the named service enabled.
sub _ci_any_branch_service {
    my ( $self, $branch_services_json, $service ) = @_;
    return 0 unless defined $branch_services_json && length $branch_services_json;
    my $parsed;
    try { $parsed = decode_json($branch_services_json); } catch { };
    return 0 unless ref($parsed) eq 'HASH';
    for my $svc ( values %$parsed ) {
        next unless ref($svc) eq 'HASH';
        return 1 if $svc->{$service};
    }
    return 0;
}

# Derive enabled_branches CSV from a services hash (any service on).
sub _ci_enabled_branches_from_services {
    my ( $self, $services ) = @_;
    return '' unless ref($services) eq 'HASH' && %$services;
    my @codes = sort grep {
        my $s = $services->{$_};
        ref($s) eq 'HASH' && ( $s->{sms} || $s->{cixl} || $s->{outbound} );
    } keys %$services;
    return join( ',', @codes );
}

# Upgrade migration: convert enabled_branches + global enables into branch_services once.
sub _ci_ensure_branch_services_migrated {
    my ($self) = @_;
    my $existing = $self->retrieve_data('branch_services');
    return if defined $existing && length $existing;

    my $raw = $self->retrieve_data('enabled_branches');
    my $enable_sms   = $self->retrieve_data('enable_sms')   ? 1 : 0;
    my $enable_phone = $self->retrieve_data('enable_phone') ? 1 : 0;
    my $enable_cixl  = $self->retrieve_data('enable_cixl')  ? 1 : 0;
    $enable_cixl = 0 unless $enable_sms;

    my @codes;
    my $all_mode = !defined $raw || $raw eq '*';
    try {
        my $rs = Koha::Libraries->search( {}, { order_by => ['branchcode'] } );
        while ( my $lib = $rs->next ) {
            my $code = $lib->branchcode // next;
            if ($all_mode) {
                push @codes, $code;
            }
            elsif ( defined $raw && $raw ne '' ) {
                my %selected = map { $_ => 1 } grep { length } split /\s*,\s*/, $raw;
                push @codes, $code if $selected{$code};
            }
        }
    } catch { };

    # Fresh install / never configured: empty matrix (strict opt-in).
    # Legacy '*' or unset with no prior config also yields empty if no services were on.
    my %matrix;
    if ( @codes && ( $enable_sms || $enable_phone || $enable_cixl ) ) {
        for my $code (@codes) {
            $matrix{$code} = {
                sms      => $enable_sms,
                cixl     => ( $enable_sms && $enable_cixl ) ? 1 : 0,
                outbound => $enable_phone,
            };
        }
    }
    elsif ( defined $raw && $raw ne '' && $raw ne '*' && @codes ) {
        # Branches were selected but globals off — keep branches with no services? Skip.
        # Preserve presence only if at least one global was on; otherwise empty.
    }

    my $normalized = $self->_ci_normalize_branch_services( \%matrix );
    my $json       = encode_json($normalized);
    my $enabled    = $self->_ci_enabled_branches_from_services($normalized);
    $self->store_data({
        branch_services  => $json,
        enabled_branches => $enabled,
    });
}

# Read Configure matrix checkboxes into JSON + derived enabled_branches.
# Inputs: svc_sms_<code>, svc_cixl_<code>, svc_outbound_<code>
sub _ci_branch_services_from_cgi {
    my ( $self, $cgi ) = @_;
    my %matrix;

    my @all_codes;
    try {
        my $rs = Koha::Libraries->search( {}, { order_by => ['branchcode'] } );
        while ( my $lib = $rs->next ) {
            push @all_codes, $lib->branchcode if $lib->branchcode;
        }
    } catch { };

    for my $code (@all_codes) {
        my $sms      = $cgi->param("svc_sms_$code")      ? 1 : 0;
        my $cixl     = $cgi->param("svc_cixl_$code")     ? 1 : 0;
        my $outbound = $cgi->param("svc_outbound_$code") ? 1 : 0;
        $cixl = 0 unless $sms;
        next unless $sms || $cixl || $outbound;
        $matrix{$code} = { sms => $sms, cixl => $cixl, outbound => $outbound };
    }

    my $normalized = $self->_ci_normalize_branch_services( \%matrix );
    my $json       = encode_json($normalized);
    my $enabled    = $self->_ci_enabled_branches_from_services($normalized);
    return ( $json, $enabled );
}

sub _ci_member_catalog {
    my ($self) = @_;
    my $raw = $self->retrieve_data('member_catalog');
    return [] unless defined $raw && length $raw;
    my $parsed;
    try { $parsed = decode_json($raw); } catch { };
    return [] unless ref($parsed) eq 'ARRAY';
    my @out;
    for my $m (@$parsed) {
        next unless ref($m) eq 'HASH' && $m->{library_id};
        my $sms = $m->{entitle_sms} ? 1 : 0;
        push @out, {
            library_id       => $m->{library_id},
            entitle_sms      => $sms,
            entitle_cixl     => ( $sms && $m->{entitle_cixl} ) ? 1 : 0,
            entitle_outbound => $m->{entitle_outbound} ? 1 : 0,
        };
    }
    return \@out;
}

sub _ci_branch_to_library {
    my ($self) = @_;
    my $raw = $self->retrieve_data('branch_to_library');
    return {} unless defined $raw && length $raw;
    my $parsed;
    try { $parsed = decode_json($raw); } catch { };
    return {} unless ref($parsed) eq 'HASH';
    my %out;
    for my $k ( keys %$parsed ) {
        my $v = $parsed->{$k};
        next unless defined $k && length $k && defined $v && length $v;
        $out{$k} = "$v";
    }
    return \%out;
}

sub _ci_member_services {
    my ($self) = @_;
    my $raw = $self->retrieve_data('member_services');
    return {} unless defined $raw && length $raw;
    my $parsed;
    try { $parsed = decode_json($raw); } catch { };
    return {} unless ref($parsed) eq 'HASH';
    my $catalog = { map { $_->{library_id} => $_ } @{ $self->_ci_member_catalog } };
    my %out;
    for my $mid ( keys %$parsed ) {
        my $svc = $parsed->{$mid};
        next unless ref($svc) eq 'HASH';
        my $ent = $catalog->{$mid} || {};
        my $sms = ( $svc->{sms} && $ent->{entitle_sms} ) ? 1 : 0;
        my $outbound = ( $svc->{outbound} && $ent->{entitle_outbound} ) ? 1 : 0;
        my $cixl = ( $sms && $svc->{cixl} && $ent->{entitle_cixl} ) ? 1 : 0;
        $out{$mid} = { sms => $sms, cixl => $cixl, outbound => $outbound };
    }
    return \%out;
}

# Type 2 Configure save: member dropdowns + entitlement-capped member services.
# Returns (branch_services_json, enabled_branches, branch_to_library_json, member_services_json).
sub _ci_type2_services_from_cgi {
    my ( $self, $cgi ) = @_;
    my $catalog = { map { $_->{library_id} => $_ } @{ $self->_ci_member_catalog } };
    my %member_services;
    for my $mid ( keys %$catalog ) {
        my $ent = $catalog->{$mid};
        my $sms = ( $cgi->param("mem_sms_$mid") && $ent->{entitle_sms} ) ? 1 : 0;
        my $outbound = ( $cgi->param("mem_outbound_$mid") && $ent->{entitle_outbound} ) ? 1 : 0;
        my $cixl = ( $sms && $cgi->param("mem_cixl_$mid") && $ent->{entitle_cixl} ) ? 1 : 0;
        $member_services{$mid} = { sms => $sms, cixl => $cixl, outbound => $outbound };
    }

    my %branch_map;
    my %branch_services;
    my @all_codes;
    try {
        my $rs = Koha::Libraries->search( {}, { order_by => ['branchcode'] } );
        while ( my $lib = $rs->next ) {
            push @all_codes, $lib->branchcode if $lib->branchcode;
        }
    } catch { };

    for my $code (@all_codes) {
        my $mid = scalar $cgi->param("branch_member_$code");
        $mid = defined $mid ? "$mid" : '';
        $mid =~ s/^\s+|\s+$//g;
        next unless length $mid;
        next unless $catalog->{$mid};
        $branch_map{$code} = $mid;
        my $ms = $member_services{$mid} || {};
        next unless $ms->{sms} || $ms->{outbound} || $ms->{cixl};
        $branch_services{$code} = {
            sms      => $ms->{sms} ? 1 : 0,
            cixl     => $ms->{cixl} ? 1 : 0,
            outbound => $ms->{outbound} ? 1 : 0,
        };
    }

    my $normalized = $self->_ci_normalize_branch_services( \%branch_services );
    return (
        encode_json($normalized),
        $self->_ci_enabled_branches_from_services($normalized),
        encode_json( \%branch_map ),
        encode_json( \%member_services ),
    );
}

sub _ci_configure_template_params {
    my ( $self, %extra ) = @_;
    my $consortia_mode = $self->retrieve_data('consortia_mode') // 'shared';
    my %params = (
        host                               => $self->retrieve_data('host'),
        username                           => $self->retrieve_data('username'),
        password_set                       => ( length( $self->retrieve_data('password') // '' ) ? 1 : 0 ),
        archive_dir                        => $self->retrieve_data('archive_dir') || $default_archive_dir,
        archive_retention_days             => $self->_ci_archive_retention_days( $self->retrieve_data('archive_retention_days') ),
        sftp_port                          => $self->_ci_sftp_port( $self->retrieve_data('sftp_port') ),
        sftp_host_key                      => $self->retrieve_data('sftp_host_key') // '',
        sftp_identity_file                 => $self->retrieve_data('sftp_identity_file') // '',
        sftp_public_key                    => $self->_ci_sftp_public_key,
        skip_odue_if_other_if_sms_or_email => $self->retrieve_data('skip_odue_if_other_if_sms_or_email'),
        enable_phone                       => $self->retrieve_data('enable_phone'),
        enable_sms                         => $self->retrieve_data('enable_sms'),
        include_messagetext                => $self->_ci_include_messagetext_enabled,
        consortia_mode                     => $consortia_mode,
        production_data                    => $self,
        section_order                      => $self->retrieve_data('section_order') || 'message_type,patron,items,call,sms,message',
        libraries                          => $self->_ci_libraries_for_configure,
        bootstrap_api_url                  => $self->_ci_public_bootstrap_url( $self->retrieve_data('bootstrap_api_url') ),
        bootstrap_library_id               => $self->retrieve_data('bootstrap_library_id'),
        bootstrap_claimed_at               => $self->retrieve_data('bootstrap_claimed_at'),
        template_upgrade_version           => $self->retrieve_data('template_upgrade_version'),
        template_upgrade_updated           => $self->retrieve_data('template_upgrade_updated'),
        template_upgrade_customized        => [ grep { length } split /,/, ( $self->retrieve_data('template_upgrade_customized') // '' ) ],
        template_upgrade_review            => $self->_ci_template_upgrade_review_rows,
        %extra,
    );
    if ( $consortia_mode eq 'independent' ) {
        my $catalog = $self->_ci_member_catalog;
        my $ms      = $self->_ci_member_services;
        my $map     = $self->_ci_branch_to_library;
        my @members;
        for my $m (@$catalog) {
            my $eff = $ms->{ $m->{library_id} } || {};
            push @members, {
                %$m,
                sms      => $eff->{sms} ? 1 : 0,
                cixl     => $eff->{cixl} ? 1 : 0,
                outbound => $eff->{outbound} ? 1 : 0,
            };
        }
        $params{member_catalog} = \@members;
        for my $lib ( @{ $params{libraries} } ) {
            $lib->{member_library} = $map->{ $lib->{branchcode} } // '';
        }
    }
    return %params;
}

# Per-branch service check. Default OFF (strict opt-in) once branch_services exists.
# Legacy fallback: enabled_branches + global enable_sms/enable_phone when matrix absent.
sub _ci_branch_service_enabled {
    my ( $self, $branchcode, $service ) = @_;
    $service = '' unless defined $service;
    return 0 unless $service eq 'sms' || $service eq 'cixl' || $service eq 'outbound';

    $self->_ci_ensure_branch_services_migrated;
    my $raw = $self->retrieve_data('branch_services');
    if ( defined $raw && length $raw ) {
        return 0 unless defined $branchcode && length $branchcode;
        my $services = $self->_ci_branch_services;
        my $svc = $services->{$branchcode} || {};
        return $svc->{$service} ? 1 : 0;
    }

    # Legacy path (should be rare after migration).
    return 0 unless $self->_ci_branch_enabled($branchcode);
    return $self->retrieve_data('enable_sms')   ? 1 : 0 if $service eq 'sms';
    return $self->retrieve_data('enable_phone') ? 1 : 0 if $service eq 'outbound';
    return 0;
}

# Legacy branch enablement (any service). Prefer _ci_branch_service_enabled for filters.
sub _ci_branch_enabled {
    my ( $self, $branchcode ) = @_;
    $self->_ci_ensure_branch_services_migrated;
    my $raw_svc = $self->retrieve_data('branch_services');
    if ( defined $raw_svc && length $raw_svc ) {
        return 1 if $self->_ci_branch_service_enabled( $branchcode, 'sms' );
        return 1 if $self->_ci_branch_service_enabled( $branchcode, 'outbound' );
        return 1 if $self->_ci_branch_service_enabled( $branchcode, 'cixl' );
        return 0;
    }
    my $raw = $self->retrieve_data('enabled_branches');
    return 1 unless defined $raw;
    return 1 if $raw eq '*';
    return 0 if $raw eq '';
    return 0 unless defined $branchcode && length $branchcode;
    my %set = map { $_ => 1 } grep { length } split /\s*,\s*/, $raw;
    return $set{$branchcode} ? 1 : 0;
}

sub install {
    my ($self, $args) = @_;
    $self->_ensure_message_status_values();
    $self->_ci_ensure_sftp_keys;
    return 1;
}

sub upgrade {
    my ($self, $args) = @_;
    $self->_ci_ensure_branch_services_migrated;
    $self->_ci_upgrade_message_templates;
    $self->_ensure_message_status_values();
    $self->_ci_ensure_sftp_keys;
    return 1;
}

# Rewrite untouched canned CirriusImpact notices to the current multi-item shape;
# hand-edited ones are listed on the Configure page for manual review.
sub _ci_upgrade_message_templates {
    my ($self) = @_;
    my $log = Koha::Logger->get({ interface => 'plugin', category => 'CirriusImpact', prefix => 0 });
    my $res = eval {
        require Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates;
        Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates::run_upgrade();
    };
    unless ( $res && $res->{ok} ) {
        $log->error( "CirriusImpact template upgrade failed: " . ( $res ? $res->{error} : ( $@ // 'unknown error' ) ) );
        return 0;
    }
    $log->info($_) for split /\n/, $res->{log};
    $self->store_data({
        template_upgrade_version    => $VERSION,
        template_upgrade_updated    => $res->{updated},
        template_upgrade_customized => join( ',', @{ $res->{customized} } ),
    });
    return 1;
}

sub uninstall { return 1; }

=head2 _ensure_message_status_values

Ensures the C<message_queue.status> ENUM column accepts plugin-specific values:

=over 4

=item C<'transmitted'> — set by the plugin when a notice is written into the outbound CSV.

=item C<'inprogress'> — set by the remote CirriusImpact service via the REST API when
the notice file has been received and delivery is underway. Using C<'inprogress'>
instead of C<'pending'> prevents Koha from re-queuing the notice for another pickup.

=back

The remote service may also set C<'sent'> or C<'failed'> via the REST API once final
delivery is known.

Idempotent: appends only missing values. Existing ENUM values are preserved.

=cut

sub _ensure_message_status_values {
    my ($self) = @_;

    my @required = qw(transmitted inprogress);

    my $log = eval { Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 }) };

    my $dbh = eval { C4::Context->dbh };
    unless ($dbh) {
        warn "CirriusImpact: no database handle available, skipping message_queue.status ENUM check\n";
        return 1;
    }

    my $col_info = eval {
        $dbh->selectrow_hashref(q{
            SELECT COLUMN_TYPE
            FROM INFORMATION_SCHEMA.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE()
              AND TABLE_NAME = 'message_queue'
              AND COLUMN_NAME = 'status'
        });
    };
    if ($@ || !$col_info || !$col_info->{COLUMN_TYPE}) {
        warn "CirriusImpact: could not introspect message_queue.status column ($@)\n" if $@;
        return 1;
    }

    my $type = $col_info->{COLUMN_TYPE};

    unless ($type =~ /^enum\((.*)\)\s*$/i) {
        warn "CirriusImpact: unexpected message_queue.status column type '$type', skipping ALTER\n";
        return 1;
    }
    my $values = $1;

    my @missing;
    for my $req (@required) {
        push @missing, $req unless $values =~ /'$req'/i;
    }
    if (!@missing) {
        $log && $log->info("CirriusImpact install/upgrade: message_queue.status already allows all plugin values");
        return 1;
    }

    my $new_values = $values;
    for my $m (@missing) {
        $new_values .= qq{,'$m'};
    }

    # Default 'pending' matches the schema shipped with Koha.
    my $sql = "ALTER TABLE message_queue MODIFY COLUMN status ENUM($new_values) NOT NULL DEFAULT 'pending'";

    eval { $dbh->do($sql) };
    if ($@) {
        my $msg = "CirriusImpact: failed to extend message_queue.status ENUM (@missing): $@";
        warn "$msg\n";
        $log && $log->error($msg);
        return 0;
    }

    $log && $log->info("CirriusImpact install/upgrade: extended message_queue.status ENUM to include: " . join(', ', @missing));
    return 1;
}

# --- Encrypted plugin configuration (all data in plugin_data is encrypted at rest)

=head2 _encrypt_plugin_value

Encrypts a scalar value for storage in plugin_data using Koha::Encryption (AES-256).
Used so that all plugin configuration written to the database is encrypted.

=cut

sub _encrypt_plugin_value {
    my ( $self, $value ) = @_;
    return '' if !defined $value;
    $value = '' if ref($value);    # e.g. CGI object passed as scalar
    my $str = length($value) ? $value : '';
    return '' if $str eq '';
    try {
        my $cipher = Koha::Encryption->new;
        return $cipher->encrypt_hex($str);
    } catch {
        my $err = $_;
        die "CirriusImpact refused to store configuration in plaintext. "
          . "Koha::Encryption failed (check <encryption_key> in koha-conf.xml): $err";
    };
}

=head2 _decrypt_plugin_value

Decrypts a value from plugin_data. Returns the original string if decryption
fails (backward compatibility with existing unencrypted data).

=cut

sub _decrypt_plugin_value {
    my ( $self, $raw ) = @_;
    return undef if !defined $raw;
    return '' if $raw eq '';
    try {
        my $cipher = Koha::Encryption->new;
        my $decrypted = $cipher->decrypt_hex($raw);
        return defined $decrypted ? $decrypted : $raw;
    } catch {
        return $raw;              # not encrypted or invalid
    };
}

=head2 store_data

Override: encrypt every value before storing so all plugin configuration is encrypted at rest.

=cut

sub store_data {
    my ( $self, $data ) = @_;
    return unless ref($data) eq 'HASH';
    my %encrypted;
    for my $key ( keys %$data ) {
        my $v = $data->{$key};
        $encrypted{$key} = $self->_encrypt_plugin_value($v);
    }
    $self->SUPER::store_data( \%encrypted );
}

=head2 retrieve_data

Override: decrypt values when reading. If called with no key, returns a hash of all
plugin key => decrypted value for this plugin.

=cut

sub retrieve_data {
    my ( $self, $key ) = @_;
    if ( !defined $key || $key eq '' ) {
        my $dbh = C4::Context->dbh;
        my $sql = "SELECT plugin_key, plugin_value FROM plugin_data WHERE plugin_class = ?";
        my $sth = $dbh->prepare($sql);
        $sth->execute( $self->{'class'} );
        my %all;
        while ( my $row = $sth->fetchrow_hashref() ) {
            $all{ $row->{'plugin_key'} } = $self->_decrypt_plugin_value( $row->{'plugin_value'} );
        }
        return \%all;
    }
    my $raw = $self->SUPER::retrieve_data($key);
    return $raw if !defined $raw;
    return $self->_decrypt_plugin_value($raw);
}

sub scrub_biblio  { my ($self,$b) = @_; delete $b->{abstract}; return $b; }
sub scrub_patron  { my ($self,$p) = @_; delete $p->{password}; delete $p->{borrowernotes}; return $p; }
sub scrub_message { my ($self,$m) = @_; delete $m->{content}; delete $m->{metadata}; return $m; }

# --- Token rendering: supports {{ var.path }} and [% var.path %]; preserves literal if unresolved
sub _resolve_path {
    my ($self, $path, $ctx) = @_;
    return undef unless defined $path && ref($ctx) eq 'HASH';
    $path =~ s/^\s+|\s+$//g;
    my @parts = split /\./, $path;
    my $cur = $ctx;
    for my $p (@parts) {
        if (ref($cur) eq 'ARRAY' && $p =~ /^\d+$/) {
            $cur = $cur->[$p];
        } elsif (ref($cur) eq 'HASH') {
            $cur = $cur->{$p};
        } else {
            return undef;
        }
        return undef unless defined $cur;
    }
    return (ref($cur)) ? undef : $cur;
}

sub _render_tpl {
    my ($self, $tpl, $ctx) = @_;
    return undef unless defined $tpl;
    $tpl =~ s/\{\{\s*([^}}]+?)\s*\}\}/
        my $val = $self->_resolve_path($1,$ctx);
        defined $val ? $val : ( $1 =~ m{^ci\.} ? '' : "{{ $1 }}" );
    /ge;
    $tpl =~ s/\[\%\s*([^%\]]+?)\s*\%\]/
        my $val = $self->_resolve_path($1,$ctx); defined $val ? $val : "[% $1 %]";
    /ge;
    return $tpl;
}



# Expand Koha-style << path >> placeholders too
# and provide a wrapper that can merge YAML-derived maps
sub _expand_template {
    my ($self, $tpl, $data, $yaml) = @_;
    return '' unless defined $tpl;
    my %ctx = ();
    if (ref($data) eq 'HASH') { %ctx = (%ctx, %$data); }
    if (ref($yaml) eq 'HASH') { $ctx{yaml} = $yaml; }
    # Reuse _render_tpl but extend it to also handle << >>
    $tpl =~ s/<<\s*([^>]+?)\s*>>/
        my $val = $self->_resolve_path($1, \%ctx); defined $val ? $val : "<<$1>>";
    /ge;
    return $self->_render_tpl($tpl, \%ctx);
}
# Recursively render any structure (scalar/array/hash) with TT context
sub _render_any {
    my ($self, $value, $ctx) = @_;
    my $ref = ref $value || '';
    if (!$ref) {
        my $r = $self->_render_tpl($value, $ctx);
        return defined $r ? $r : $value;
    } elsif ($ref eq 'ARRAY') {
        return [ map { $self->_render_any($_, $ctx) } @$value ];
    } elsif ($ref eq 'HASH') {
        my %out;
        for my $k (keys %$value) {
            $out{$k} = $self->_render_any($value->{$k}, $ctx);
        }
        return \%out;
    } else {
        return $value;
    }
}

# Koha sometimes stores CirriusImpact notice YAML on one line (invalid for YAML::XS).
# Re-break known keys onto separate lines before parsing.
sub _normalize_cirriusimpact_yaml_content {
    my ($content) = @_;
    return $content unless defined $content && $content =~ /\S/;
    return $content if $content =~ /\n/;
    return $content unless $content =~ /^\s*---\s+CirriusImpact:/;

    my $body = $content;
    $body =~ s/^\s*---\s*//;
    $body =~ s/\s*---\s*$//;
    $body =~ s/\s+(patron|hold|holds|sms|call|email|whatsapp):/\n$1:/g;
    $body =~ s/(sms|call|email|whatsapp):\s*(text|script|body|subject|reference|to):/$1:\n  $2:/g;
    return "---\n$body\n---\n";
}

# Koha's ---- split deletes the newline after an empty patron value and leaves
# "patron: sms:" which YAML rejects. Put the transport key back on its own line.
sub _repair_glued_patron_key {
    my ($content) = @_;
    return $content unless defined $content;
    $content =~ s/^([ \t]*patron:)[ \t]+(sms|call|email|whatsapp):[ \t]*$/$1\n$2:/mg;
    return $content;
}

# Patron-facing sentence inside a CirriusImpact letter. Returns undef when the
# content is not a CI document or the quoted field is missing.
sub _ci_extract_quoted_field {
    my ( $content, $field ) = @_;
    return undef unless defined $content && defined $field;
    return undef unless $content =~ /CirriusImpact:\s*yes/i;
    return undef unless $content =~ /(?:^|\n)[ \t]*\Q$field\E:[ \t]*"((?:\\.|[^"\\])*)"/s;
    my $text = $1;
    $text =~ s/\\"/"/g;
    $text =~ s/\\n/\n/g;
    $text =~ s/\\t/\t/g;
    return $text;
}

sub _recover_inline_cirriusimpact_yaml {
    my ($content) = @_;
    return undef unless defined $content && $content =~ /CirriusImpact:\s*yes/i;

    my %doc = ( CirriusImpact => 'yes' );
    if ($content =~ /\bhold:\s*(\d+)/) {
        $doc{hold} = $1;
    }
    if ($content =~ /\bpatron:\s*(\d+)/) {
        $doc{patron} = $1;
    }
    if ($content =~ /\bsms:\s*text:\s*"((?:[^"\\]|\\.)*)"/s) {
        my $text = $1;
        $text =~ s/\\"/"/g;
        $doc{sms} = { text => $text };
    }
    if ($content =~ /\bcall:\s*script:\s*"((?:[^"\\]|\\.)*)"/s) {
        my $script = $1;
        $script =~ s/\\"/"/g;
        $doc{call} = { script => $script };
    }
    return \%doc if $doc{hold} || $doc{sms} || $doc{call};
    return undef;
}

sub _load_cirriusimpact_yaml_documents {
    my ($self, $content, $log, $message_id) = @_;
    # Koha leaves the header/body/footer "----" markers in until a second event is appended.
    $content =~ s/^[ \t]*----[ \t]*(?:\r?\n|\z)//mg if defined $content;
    # An empty [% borrowernumber %] plus a ---- split glues the next key onto patron.
    $content = _repair_glued_patron_key($content);
    $content = _normalize_cirriusimpact_yaml_content($content);

    my @yamls;
    my $parse_error;
    try { @yamls = Load $content; }
    catch { $parse_error = "$_"; @yamls = (); };

    @yamls = grep { ref($_) eq 'HASH' } @yamls;

    if (!@yamls) {
        my $recovered = _recover_inline_cirriusimpact_yaml($content);
        if ($recovered) {
            $log->warn(
                "CirriusImpact message $message_id: YAML parse failed; recovered sms/call/hold from inline content"
                . ($parse_error ? " ($parse_error)" : '')
            );
            push @yamls, $recovered;
        } elsif ($parse_error) {
            $log->error("CirriusImpact message $message_id: YAML parse failed: $parse_error");
        }
    }

    return @yamls;
}

sub _ci_notice_context_fields {
    my ($data) = @_;
    my $brname = $data->{library}->{branchname} // $data->{sms}->{branchname}
        // $data->{call}->{branchname} // '';
    my $fname  = $data->{patron}->{firstname} // $data->{sms}->{patronFirstName}
        // $data->{call}->{patronFirstName} // '';
    my $phone  = $data->{library}->{branchphone} // $data->{library}->{phone}
        // $data->{sms}->{phone} // '';
    my $title  = $data->{sms}->{title} // $data->{call}->{title} // '';
    return ($brname, $fname, $phone, $title);
}

sub _ci_sms_fallback_message {
    my ($self, $letter_code, $data) = @_;
    my ($brname, $fname, $phone, $title) = _ci_notice_context_fields($data);
    $brname ||= 'Your Library';
    $fname  ||= 'Patron';
    $title  ||= 'your item';
    my $lc = _ci_base_letter_code($letter_code);

    if ($lc =~ /^HOLD/) {
        return sprintf(
            '[%s] %s, Your hold for %s is available for pickup. Please pick up at %s. Questions? Call %s.',
            $brname, $fname, $title, $brname, ($phone || '')
        );
    }
    if ($lc =~ /^ODUE|^DUE/) {
        return sprintf(
            '[%s] %s, You have item(s) that are now overdue: %s. Please return them to %s. Questions? Call %s.',
            $brname, $fname, $title, $brname, ($phone || '')
        );
    }
    if ($lc =~ /^PREDUE/) {
        return sprintf(
            '[%s] %s, You have item(s) due soon: %s. Please return them to %s. Questions? Call %s.',
            $brname, $fname, $title, $brname, ($phone || '')
        );
    }
    if ($lc eq 'CHECKOUT') {
        return sprintf('[%s] %s, Thank you for checking out: %s.', $brname, $fname, $title);
    }
    if ($lc eq 'CHECKIN') {
        return sprintf('[%s] %s, Thank you for returning: %s.', $brname, $fname, $title);
    }
    return sprintf(
        '[%s] %s, Library notice regarding: %s. Questions? Call %s.',
        $brname, $fname, $title, ($phone || '')
    );
}

sub _ci_call_fallback_message {
    my ($self, $letter_code, $data) = @_;
    my ($brname, $fname, $phone, $title) = _ci_notice_context_fields($data);
    $brname ||= 'your library';
    $fname  ||= 'Patron';
    $title  ||= 'your item';
    my $lc = _ci_base_letter_code($letter_code);

    if ($lc =~ /^HOLD/) {
        return sprintf(
            'Hello %s. %s. Your hold is ready for pickup. Title: %s. Call %s for help.',
            $fname, $brname, $title, ($phone || $brname)
        );
    }
    if ($lc =~ /^ODUE|^DUE/) {
        return sprintf(
            'Hello %s. %s. You have overdue items. Title: %s. Please return them soon. Call %s.',
            $fname, $brname, $title, ($phone || $brname)
        );
    }
    if ($lc =~ /^PREDUE/) {
        return sprintf(
            'Hello %s. %s. You have items due soon. Title: %s. Call %s.',
            $fname, $brname, $title, ($phone || $brname)
        );
    }
    return sprintf(
        'Hello %s. %s. Library notice. Title: %s. Call %s.',
        $fname, $brname, $title, ($phone || $brname)
    );
}

sub _ci_apply_transport_fallback_text {
    my ($self, $data, $letter_code, $transport) = @_;
    my ($brname, $fname, $phone, $title) = _ci_notice_context_fields($data);
    $letter_code ||= $data->{message_type}->{letter_code} // '';

    if ($transport eq 'sms') {
        return if defined $data->{sms}->{text} && $data->{sms}->{text} ne '';
        my $queue = $data->{message_type}->{queue_content} // '';
        if ( $queue =~ /CirriusImpact:\s*yes/i ) {
            my $extracted = _ci_extract_quoted_field( $queue, 'text' );
            $data->{sms}->{text} = ( defined $extracted && $extracted ne '' ) ? $extracted : $queue;
            return;
        }

        my $tpl = $self->_get_notice_template($letter_code, 'sms');
        if ($tpl) {
            my $rendered = $self->_render_notice_template($tpl, $data);
            if (defined $rendered && $rendered ne '') {
                $data->{sms}->{text} = $rendered;
                return;
            }
        }

        my $fallback = $self->_ci_sms_fallback_message($letter_code, $data);
        $data->{sms}->{text} = $self->_ci_insert_title_into_text($fallback, $title);
        return;
    }

    if ($transport eq 'phone') {
        $data->{call} //= {};
        return if defined $data->{call}->{script} && $data->{call}->{script} ne '';
        my $queue = $data->{message_type}->{queue_content} // '';
        if ( $queue =~ /CirriusImpact:\s*yes/i ) {
            my $extracted = _ci_extract_quoted_field( $queue, 'script' );
            $data->{call}->{script} = ( defined $extracted && $extracted ne '' ) ? $extracted : $queue;
            return;
        }

        my $tpl = $self->_get_notice_template($letter_code, 'phone');
        if ($tpl) {
            my $rendered = $self->_render_notice_template($tpl, $data);
            if (defined $rendered && $rendered ne '') {
                $data->{call}->{script} = $rendered;
                return;
            }
        }

        my $fallback = $self->_ci_call_fallback_message($letter_code, $data);
        $data->{call}->{script} = $self->_ci_insert_title_into_text($fallback, $title);
    }
}

# Generate CSV output from message data
sub _generate_csv_output {
    my ($self, $message_data) = @_;
    
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # HOLDDGST digest grouping: Group individual HOLDDGST messages by patron and transport
    $log->info("Starting HOLDDGST digest grouping with " . scalar @$message_data . " messages");
    my @grouped_message_data;
    my %holddgst_groups;
    
    # First pass: group HOLDDGST messages by patron and transport
    for my $msg (@$message_data) {
        my $mt = $msg->{message_type} || {};
        my $letter_code = $mt->{letter_code} || '';
        
        if (_ci_base_letter_code($letter_code) eq 'HOLDDGST' && !$mt->{ci_combined}) {
            $log->info("Processing HOLDDGST message for digest grouping");
            # Debug: show message structure
            $log->info("Message structure keys: " . join(', ', keys %$msg));
            if ($msg->{sms}) { $log->info("SMS keys: " . join(', ', keys %{$msg->{sms}})); }
            if ($msg->{call}) { $log->info("Call keys: " . join(', ', keys %{$msg->{call}})); }
            
            # Find the transport section with data
            my $transport = '';
            my $patron_id = '';
            
            if ($mt->{sms} && $mt->{sms}->{PatronID}) {
                $transport = 'sms';
                $patron_id = $mt->{sms}->{PatronID};
                $log->info("Found SMS transport for patron $patron_id");
            } elsif ($mt->{call} && $mt->{call}->{PatronID}) {
                $transport = 'phone';
                $patron_id = $mt->{call}->{PatronID};
                $log->info("Found Phone transport for patron $patron_id");
            } elsif ($mt->{email} && $mt->{email}->{PatronID}) {
                $transport = 'email';
                $patron_id = $mt->{email}->{PatronID};
                $log->info("Found Email transport for patron $patron_id");
            }
            
            if ($patron_id && $transport) {
                my $key = $patron_id . '_' . $transport;
                push @{$holddgst_groups{$key}}, $msg;
                $log->info("Added HOLDDGST message to group: $key");
            } else {
                # If we can't determine patron/transport, keep as individual message
                $log->info("Could not determine patron/transport for HOLDDGST message, keeping as individual");
                push @grouped_message_data, $msg;
            }
        } else {
            # Non-HOLDDGST messages go through unchanged
            push @grouped_message_data, $msg;
        }
    }
    
    # Second pass: create digest messages for grouped HOLDDGST messages
    for my $key (keys %holddgst_groups) {
        my @group = @{$holddgst_groups{$key}};
        
        # Helper function to extract titles and dates from a message
        my $extract_titles_dates = sub {
            my ($msg) = @_;
            my @titles;
            my @dates;
            my $mt = $msg->{message_type} || {};
            
            # Check all transport sections for titles
            TRANSPORT: for my $transport (qw(sms call email whatsapp)) {
                if ($mt->{$transport}) {
                    my $section = $mt->{$transport};
                    # First, check if title_list is already populated (from backfill)
                    if ($section->{title_list} && ref($section->{title_list}) eq 'ARRAY' && @{$section->{title_list}}) {
                        # Use title_list directly - dedupe and add
                        my %seen;
                        for my $t (@{$section->{title_list}}) {
                            push @titles, $t if defined $t && $t ne '' && !$seen{$t}++;
                        }
                        if ($section->{date_list} && ref($section->{date_list}) eq 'ARRAY') {
                            my %seen;
                            for my $d (@{$section->{date_list}}) {
                                push @dates, $d if defined $d && $d ne '' && !$seen{$d}++;
                            }
                        } elsif ($section->{date} && $section->{date} ne '') {
                            push @dates, $section->{date};
                        }
                        next TRANSPORT; # Skip text extraction if we have title_list
                    }
                    
                    # Fallback: extract from explicit title field
                    my $explicit_title = $section->{title} || '';
                    if ($explicit_title) {
                        # Check if title already contains multiple titles (semicolon-separated)
                        if ($explicit_title =~ /;/) {
                            my @split_titles = split(/\s*;\s*/, $explicit_title);
                            my %seen;
                            for my $t (@split_titles) {
                                $t =~ s/^\s+|\s+$//g;
                                push @titles, $t if $t ne '' && !$seen{$t}++;
                            }
                        } else {
                            push @titles, $explicit_title if $explicit_title ne '';
                        }
                    }
                    
                    # Also collect dates
                    push @dates, $section->{date} if $section->{date} && $section->{date} ne '';
                }
            }
            
            return (\@titles, \@dates);
        };
        
        if (@group == 1) {
            # Single message - but still need to ensure title and messageText are correct
            my $msg = $group[0];
            my ($titles_ref, $dates_ref) = $extract_titles_dates->($msg);
            my @titles = @$titles_ref;
            my @dates = @$dates_ref;
            
            # Dedupe
            my %seen_title;
            @titles = grep { defined $_ && $_ ne '' && !$seen_title{$_}++ } @titles;
            my %seen_date;
            @dates = grep { defined $_ && $_ ne '' && !$seen_date{$_}++ } @dates;
            
            if (@titles > 1) {
                # Multiple titles - update title field but preserve template content from Koha
                my $combined_title = join('; ', @titles);
                my $mt = $msg->{message_type} || {};
                
                # Also extract and combine itemsID_list if present
                my @items_ids;
                for my $transport (qw(sms call email whatsapp)) {
                    if ($mt->{$transport} && $mt->{$transport}->{itemsID_list} && ref($mt->{$transport}->{itemsID_list}) eq 'ARRAY') {
                        my %seen;
                        for my $id (@{$mt->{$transport}->{itemsID_list}}) {
                            push @items_ids, $id if defined $id && $id ne '' && !$seen{$id}++;
                        }
                        last; # Use first transport section found
                    }
                }
                my $combined_itemsID = @items_ids > 1 ? join('; ', @items_ids) : (@items_ids ? $items_ids[0] : '');
                
                # Update title and itemsID fields, but preserve template text from Koha
                for my $transport (qw(sms call email whatsapp)) {
                    if ($mt->{$transport}) {
                        my $section = $mt->{$transport};
                        $section->{title} = $combined_title;
                        if ($combined_itemsID) {
                            $section->{itemsID} = $combined_itemsID;
                        }
                        # DO NOT override text/script/body - use template content from Koha
                    }
                }
            }
            
            push @grouped_message_data, $msg;
        } else {
            # Multiple messages, create digest
            my $digest_msg = { %{$group[0]} };  # Start with first message
            
            # Combine titles and dates from all messages
            my @titles;
            my @dates;
            for my $msg (@group) {
                my ($titles_ref, $dates_ref) = $extract_titles_dates->($msg);
                push @titles, @$titles_ref;
                push @dates, @$dates_ref;
            }
            
            # Dedupe while preserving order
            my %seen_title;
            @titles = grep { defined $_ && $_ ne '' && !$seen_title{$_}++ } @titles;
            my %seen_date;
            @dates = grep { defined $_ && $_ ne '' && !$seen_date{$_}++ } @dates;

            # Update the digest message with combined titles and rebuild message text
            # Koha creates separate messages per hold, so we need to rebuild the text for multiple holds
            my $combined_title = join('; ', @titles);
            my $digest_mt = $digest_msg->{message_type} || {};
            my $count = scalar @titles;
            
            # Get the first date (soonest pickup date)
            my $first_date = '';
            if (@dates) {
                my @filtered = grep { defined && $_ ne '' } @dates;
                $first_date = $filtered[0] // '';
            }
            my $shown_date = $self->_ci_display_date($first_date);
            
            # Get branch info from first message - check multiple sources
            my $branchname = '';
            my $branchphone = '';
            if ($digest_msg->{library} && ref($digest_msg->{library}) eq 'HASH') {
                $branchname = $digest_msg->{library}->{name} || $digest_msg->{library}->{branchname} || '';
                $branchphone = $digest_msg->{library}->{phone} || $digest_msg->{library}->{branchphone} || '';
            }
            # Also check transport sections for branch info
            if (!$branchname && $digest_mt->{sms}) {
                $branchname = $digest_mt->{sms}->{branchname} || $digest_mt->{sms}->{branch} || '';
            }
            if (!$branchname && $digest_mt->{call}) {
                $branchname = $digest_mt->{call}->{branchname} || $digest_mt->{call}->{branch} || '';
            }
            if (!$branchphone && $digest_mt->{call}) {
                $branchphone = $digest_mt->{call}->{branchphone} || '';
            }
            # If still no branchname, try to get from any message in the group
            if (!$branchname) {
                for my $msg (@group) {
                    my $mt = $msg->{message_type} || {};
                    if ($mt->{call} && $mt->{call}->{branchname}) {
                        $branchname = $mt->{call}->{branchname};
                        last;
                    } elsif ($mt->{sms} && $mt->{sms}->{branchname}) {
                        $branchname = $mt->{sms}->{branchname};
                        last;
                    }
                }
            }
            
            # Get patron firstname
            my $firstname = '';
            if ($digest_msg->{patron} && ref($digest_msg->{patron}) eq 'HASH') {
                $firstname = $digest_msg->{patron}->{firstname} || '';
            }
            if (!$firstname && $digest_mt->{call}) {
                $firstname = $digest_mt->{call}->{patronFirstName} || '';
            }
            
            # Try to fetch and re-render template from Koha, otherwise fall back to hardcoded format
            # This ensures template updates in Koha are reflected in digest messages
            my $sms_template = $self->_get_notice_template('HOLDDGST', 'sms');
            my $call_template = $self->_get_notice_template('HOLDDGST', 'phone');
            
            # Build combined holds data for template rendering
            my @combined_holds;
            for my $msg (@group) {
                if ($msg->{holds} && ref($msg->{holds}) eq 'ARRAY') {
                    push @combined_holds, @{$msg->{holds}};
                }
            }
            
            # Update SMS text - use template if available, otherwise hardcoded format
            if ($digest_mt->{sms}) {
                $digest_mt->{sms}->{title} = $combined_title;
                if ($sms_template && @combined_holds) {
                    # Re-render template with combined holds data
                    my $template_data = {
                        branch => $digest_msg->{library} || {},
                        borrower => $digest_msg->{patron} || {},
                        holds => \@combined_holds,
                        biblio => $combined_holds[0]->{biblio} || {},
                        hold => $combined_holds[0]->{hold} || {},
                    };
                    $digest_mt->{sms}->{text} = $self->_render_notice_template($sms_template, $template_data);
                } else {
                    # Fallback to hardcoded format matching template structure
                    if ($count > 1) {
                        my $title_list = _ci_notice_titles( \@titles, '; ' );
                        $digest_mt->{sms}->{text} = sprintf(
                            "%s: You have %d holds ready for pickup: %s. Pickup by %s.",
                            $branchname || 'Library',
                            $count,
                            $title_list,
                            $shown_date || $first_date
                        );
                    } else {
                        $digest_mt->{sms}->{text} = sprintf(
                            "%s: Hold ready: %s. Pickup by %s.",
                            $branchname || 'Library',
                            $combined_title,
                            $shown_date || $first_date
                        );
                    }
                }
            }
            
            # Update call script - use template if available, otherwise hardcoded format
            if ($digest_mt->{call}) {
                $digest_mt->{call}->{title} = $combined_title;
                if ($call_template && @combined_holds) {
                    # Re-render template with combined holds data
                    # Build data structure matching Koha's template expectations
                    my $template_data = {
                        branch => {
                            %{$digest_msg->{library} || {}},
                            branchname => $branchname,
                            branchphone => $branchphone,
                        },
                        borrower => {
                            %{$digest_msg->{patron} || {}},
                            firstname => $firstname,
                        },
                        holds => \@combined_holds,
                        biblio => $combined_holds[0]->{biblio} || {},
                        hold => $combined_holds[0]->{hold} || {},
                    };
                    my $rendered = $self->_render_notice_template($call_template, $template_data);
                    if ($rendered && $rendered ne '') {
                        $digest_mt->{call}->{script} = $rendered;
                        $log->info("HOLDDGST digest: Used template for call script");
                    } else {
                        $log->info("HOLDDGST digest: Template rendering failed, using fallback");
                        # Fall through to hardcoded format
                        goto FALLBACK_CALL;
                    }
                } else {
                    $log->info("HOLDDGST digest: Template not found (call_template=" . ($call_template ? "found" : "not found") . ", holds=" . scalar(@combined_holds) . "), using fallback");
                    FALLBACK_CALL:
                    # Fallback to hardcoded format matching template structure
                    if ($count > 1) {
                        my $title_list = _ci_notice_titles( \@titles, ', ' );
                        # Match template format: "Hello [name]. You have [count] holds ready for pickup: [titles] at [branch]. Please pickup by [date]. Call [phone]."
                        $digest_mt->{call}->{script} = sprintf(
                            "Hello %s. You have %d holds ready for pickup: %s at %s. Please pickup by %s. Call %s.",
                            $firstname || 'Patron',
                            $count,
                            $title_list,
                            $branchname || 'Library',
                            $shown_date || $first_date,
                            $branchphone || ''
                        );
                    } else {
                        $digest_mt->{call}->{script} = sprintf(
                            "Hello %s. a hold ready for pickup: %s at %s. Please pickup by %s. Call %s.",
                            $firstname || 'Patron',
                            $combined_title,
                            $branchname || 'Library',
                            $shown_date || $first_date,
                            $branchphone || ''
                        );
                    }
                }
            } elsif ($digest_msg->{library} && ref($digest_msg->{library}) eq 'HASH' && $count > 1) {
                # If call section missing but library data available, create it
                my $library = $digest_msg->{library};
                my $title_list = _ci_notice_titles( \@titles, ', ' );
                $digest_mt->{call} = {
                    patronFirstName => $digest_msg->{patron}->{firstname} || 'Patron',
                    branchname      => $library->{name} || $library->{branchname} || 'Library',
                    branchphone     => $library->{phone} || $library->{branchphone} || '',
                    script          => sprintf(
                        "Hello %s. You have %d holds ready for pickup: %s. Pickup by %s. Call %s.",
                        $digest_msg->{patron}->{firstname} || 'Patron',
                        $count,
                        $title_list,
                        $shown_date || $first_date,
                        ($library->{phone} || $library->{branchphone}) || ''
                    ),
                };
            }
            
            # Update email body if present
            if ($digest_mt->{email}) {
                $digest_mt->{email}->{title} = $combined_title;
                # Email body can stay as-is from template or be updated similarly if needed
            }
            
            push @grouped_message_data, $digest_msg;
            $log->info("Created HOLDDGST digest for $key with " . scalar @group . " messages, titles: $combined_title");
        }
    }
    
    # Use grouped messages for CSV generation
    $message_data = \@grouped_message_data;
    
    # CSV_HEADER_5 keeps the existing CSV_HEADER_4 contract intact and adds
    # CIXLEnabled after messageText. Keep both columns present so positional
    # processor mapping remains stable when messageText content is disabled.
    my @headers = qw(
        commType language notificationType notificationLevel patronBarCode 
        STAB_userSalutation patronFirstName patronLastName phone email 
        LibraryCode branch branchname itemsID date title DeliveryOptionID LanguageID 
        NotificationTypeID ReportingOrgID PatronID ItemRecordID RequestID 
        PickupAreaDescription TxnID AccountBalance kohaNotificationType messageText
        CIXLEnabled
    );
    
    # Populate messageText only when enabled. Koha renders the correct
    # branch/library context before export, so this is safe in both modes.
    my $include_messagetext = $self->_ci_include_messagetext_enabled;
    
    my @csv_lines;
    push @csv_lines, join(',', @headers);
    
    # Process each message
    for my $message (@$message_data) {
        # Extract data from the nested structure - data is under message_type
        my $message_type = $message->{message_type} || {};
        
        # Find the actual transport section that has data (sms, call, email, whatsapp)
        my $transport_section = undef;
        my $transport = '';
        my $commType = '';
        my $original_transport = $message_type->{transport} || '';
        
        # Skip print transport messages - they're not supported by CirriusImpact
        if ($original_transport eq 'print') {
            next;
        }
        
        # Check which transport section has meaningful data (patron data fields)
        if ($message_type->{sms} && ref($message_type->{sms}) eq 'HASH' && 
            ($message_type->{sms}->{PatronID} || $message_type->{sms}->{patronFirstName} || $message_type->{sms}->{patronBarCode})) {
            $transport_section = $message_type->{sms};
            $transport = 'sms';
            $commType = 'T';
        } elsif ($message_type->{call} && ref($message_type->{call}) eq 'HASH' && 
            ($message_type->{call}->{PatronID} || $message_type->{call}->{patronFirstName} || $message_type->{call}->{patronBarCode})) {
            $transport_section = $message_type->{call};
            $transport = 'phone';
            $commType = 'V';
        } elsif ($message_type->{email} && ref($message_type->{email}) eq 'HASH' && 
            ($message_type->{email}->{PatronID} || $message_type->{email}->{patronFirstName} || $message_type->{email}->{patronBarCode})) {
            $transport_section = $message_type->{email};
            $transport = 'email';
            $commType = 'E';
        } elsif ($message_type->{whatsapp} && ref($message_type->{whatsapp}) eq 'HASH' && 
            ($message_type->{whatsapp}->{PatronID} || $message_type->{whatsapp}->{patronFirstName} || $message_type->{whatsapp}->{patronBarCode})) {
            $transport_section = $message_type->{whatsapp};
            $transport = 'whatsapp';
            $commType = 'W';
        }
        
        # Skip if no transport section found
        next unless $transport_section;
        
        # Build row data from the transport section
        my %row_data;
        $row_data{commType} = $commType;
        $row_data{language} = _ci_normalize_language($transport_section->{language});
        # Get notification type and level from configurable mapping
        my $letter_code = $transport_section->{meta}->{letter_code} || $message_type->{letter_code} || '';
        my $notification_info = $self->_get_notification_type_and_level($letter_code);
        $row_data{notificationType} = $notification_info->{type} || '';
        $row_data{notificationLevel} = $notification_info->{level} || '';
        $row_data{patronBarCode} = $transport_section->{patronBarCode} || '';
        $row_data{STAB_userSalutation} = $transport_section->{STAB_userSaluation} || '';
        $row_data{patronFirstName} = $transport_section->{patronFirstName} || '';
        $row_data{patronLastName} = $transport_section->{patronLastName} || '';
        $row_data{phone} = $transport_section->{phone} || '';
        $row_data{email} = $transport_section->{email} || '';
        $row_data{LibraryCode} = $transport_section->{branch} || '';
        $row_data{branch} = $transport_section->{branch} || '';
        $row_data{branchname} = $transport_section->{branchname} || '';
        $row_data{itemsID} = $transport_section->{itemsID} || '';
        $row_data{date} = $self->_format_date($transport_section->{date} || '');
        $row_data{title} = $transport_section->{title} || '';
        $row_data{DeliveryOptionID} = $transport_section->{DeliveryOptionID} || '';
        # CIXL short-URL flag for the processor (requires SMS + branch CIXL).
        $row_data{CIXLEnabled} =
          ( $transport eq 'sms'
              && $self->_ci_branch_service_enabled( $row_data{branch}, 'sms' )
              && $self->_ci_branch_service_enabled( $row_data{branch}, 'cixl' ) )
          ? 1
          : 0;
        $row_data{LanguageID} = $transport_section->{LanguageID} || '';
        $row_data{NotificationTypeID} = $transport_section->{NotificationTypeID} || '';
        $row_data{ReportingOrgID} = $transport_section->{ReportingOrgID} || '';
        $row_data{PatronID} = $transport_section->{PatronID} || '';
        $row_data{ItemRecordID} = $transport_section->{ItemRecordID} || '';
        $row_data{RequestID} = $transport_section->{RequestID} || '';
        $row_data{PickupAreaDescription} = $transport_section->{PickupAreaDescription} || '';
        my $mq_id = $message_type->{message_id} || '';
        $row_data{TxnID} = (defined $transport_section->{TxnID} && $transport_section->{TxnID} ne '')
            ? $transport_section->{TxnID}
            : $mq_id;
        $row_data{AccountBalance} = $transport_section->{AccountBalance} || '';
        # kohaNotificationType is the Koha letter code (moved to end)
        $row_data{kohaNotificationType} = $letter_code;
        
        # Add message text based on transport type (if enabled in configuration)
        if ($include_messagetext) {
            my $message_text = '';
            if ($transport eq 'sms') {
                $message_text = $transport_section->{text} || '';
            } elsif ($transport eq 'phone') {
                $message_text = $transport_section->{script} || '';
            } elsif ($transport eq 'email') {
                $message_text = $transport_section->{body} || $transport_section->{subject} || '';
            } elsif ($transport eq 'whatsapp') {
                $message_text = $transport_section->{text} || '';
            }
            if ( $message_text =~ /CirriusImpact:\s*yes/i ) {
                my $field = $transport eq 'phone' ? 'script' : ( $transport eq 'email' ? 'body' : 'text' );
                my $extracted = _ci_extract_quoted_field( $message_text, $field );
                $message_text = $extracted if defined $extracted && $extracted ne '';
            }
            # SMS keeps the library's dateformat; voice speaks the month name.
            $message_text = $self->_ci_speak_dates_in_text( $message_text, $row_data{language} )
              if $transport eq 'phone';
            $row_data{messageText} = $message_text;
        }
        
        # Create CSV row
        my @row_values;
        for my $header (@headers) {
            my $value = $row_data{$header} || '';
            # Escape CSV values (handle commas and quotes)
            if ($value =~ /[,"\n\r]/) {
                $value =~ s/"/""/g;  # Escape quotes
                $value = "\"$value\"";  # Wrap in quotes
            }
            push @row_values, $value;
        }
        push @csv_lines, join(',', @row_values);
    }
    
    return join("\n", @csv_lines) . "\n";
}

# POST + op=cud-* + a Koha CSRF token. GET cannot change configuration.
sub _ci_mutating_request_ok {
    my ( $self, $cgi ) = @_;
    my $method = uc( $cgi->request_method // 'GET' );
    my $op     = scalar $cgi->param('op') // '';
    return 0 unless $method eq 'POST' && $op =~ /\Acud-/;
    my $token      = scalar $cgi->param('csrf_token');
    my $session_id = $cgi->cookie('CGISESSID');
    return 0 unless defined $token && length $token && defined $session_id && length $session_id;
    my $ok = eval {
        require Koha::Token;
        Koha::Token->new->check_csrf({
            session_id => $session_id,
            token      => $token,
        });
    };
    return $ok ? 1 : 0;
}

sub _ci_archive_retention_days {
    my ( $self, $value ) = @_;
    return $value if defined $value && $value =~ /\A\d+\z/ && $value >= 1 && $value <= 365;
    return 14;
}

sub _ci_sftp_port {
    my ( $self, $value ) = @_;
    return $value if defined $value && $value =~ /\A\d+\z/ && $value >= 1 && $value <= 65535;
    return 222;
}

sub _ci_secure_directory {
    my ( $self, $dir ) = @_;
    return unless defined $dir && length $dir;
    my $old = umask 0077;
    if ( !-d $dir ) {
        make_path( $dir, { mode => 0700, chmod => 0700 } )
          or die "Failed to create directory $dir: $!";
    }
    chmod 0700, $dir;
    umask $old;
    return 1;
}

sub _ci_write_private_file {
    my ( $self, $path, $data ) = @_;
    my $old = umask 0077;
    write_file( $path, $data );
    chmod 0600, $path;
    umask $old;
    return 1;
}

# Delete this plugin's archive CSVs older than the retention window.
sub _ci_prune_archive {
    my ( $self, $dir, $log ) = @_;
    return unless defined $dir && -d $dir;
    my $days = $self->_ci_archive_retention_days( $self->retrieve_data('archive_retention_days') );
    my $cutoff = time - ( $days * 86400 );
    opendir my $dh, $dir or return;
    while ( my $name = readdir $dh ) {
        next unless $name =~ /\A\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-Notices-.+\.csv\z/;
        my $path = "$dir/$name";
        next unless -f $path;
        my $mtime = (stat $path)[9];
        next unless defined $mtime && $mtime < $cutoff;
        if ( unlink $path ) {
            $log->info("CI - pruned archive $path") if $log;
        }
    }
    closedir $dh;
    return;
}

# Fetch and store a missing host key, and create a client key when none is saved.
# Existing values are left as they are. A failure here does not stop the upgrade.
sub _ci_ensure_sftp_keys {
    my ($self) = @_;
    my $log = eval { Koha::Logger->get({ interface => 'plugin', category => 'CirriusImpact', prefix => 0 }) };
    my $host = $self->retrieve_data('host') // '';
    $host =~ s/\A\s+|\s+\z//g;
    my $port = $self->_ci_sftp_port( $self->retrieve_data('sftp_port') );
    my %save;

    my $host_key = $self->retrieve_data('sftp_host_key') // '';
    $host_key =~ s/\A\s+|\s+\z//g;
    if ( !length $host_key && length $host ) {
        my $fetched = eval { $self->_ci_fetch_host_key( $host, $port ) };
        if ( defined $fetched && length $fetched ) {
            $save{sftp_host_key} = $fetched;
            $log->info("CI - stored SFTP host key for $host port $port") if $log;
        }
        else {
            $log->warn("CI - could not fetch an SFTP host key for $host port $port") if $log;
        }
    }

    my $identity = $self->retrieve_data('sftp_identity_file') // '';
    $identity =~ s/\A\s+|\s+\z//g;
    if ( !length $identity || !-r $identity ) {
        my $dir = eval { $self->_ci_sftp_key_dir };
        my $path = length $identity ? $identity : ( $dir ? "$dir/id_ed25519" : '' );
        if ( length $path ) {
            my $made = eval { $self->_ci_generate_identity($path) };
            if ( $made && -r $made ) {
                $save{sftp_identity_file} = $made;
                $log->info("CI - stored SFTP private key at $made") if $log;
            }
            else {
                $log->warn("CI - could not create an SFTP private key at $path") if $log;
            }
        }
    }

    $self->store_data(\%save) if %save;
    return 1;
}

sub _ci_sftp_key_dir {
    my ($self) = @_;
    my $archive = $self->retrieve_data('archive_dir') // '';
    $archive =~ s/\A\s+|\s+\z//g;
    my $parent;
    if ( length $archive ) {
        $parent = dirname($archive);
    }
    else {
        my $plugins = C4::Context->config('pluginsdir');
        $plugins = $plugins->[0] if ref $plugins eq 'ARRAY';
        $parent = dirname($plugins) if $plugins;
    }
    return unless $parent;
    my $dir = "$parent/CirriusImpact_keys";
    $self->_ci_secure_directory($dir);
    return $dir;
}

sub _ci_generate_identity {
    my ( $self, $path ) = @_;
    return $path if defined $path && -r $path;
    return unless defined $path && length $path;
    $self->_ci_secure_directory( dirname($path) );
    my $old = umask 0077;
    system( 'ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', $path, '-C', 'cirriusimpact' );
    umask $old;
    return unless -r $path;
    chmod 0600, $path;
    chmod 0644, "$path.pub" if -f "$path.pub";
    return $path;
}

sub _ci_sftp_public_key {
    my ($self) = @_;
    my $path = $self->retrieve_data('sftp_identity_file') // '';
    $path =~ s/\A\s+|\s+\z//g;
    return '' unless length $path && -r $path;
    my $pub = "$path.pub";
    if ( -r $pub ) {
        open my $fh, '<', $pub or return '';
        my $line = <$fh> // '';
        close $fh;
        $line =~ s/\A\s+|\s+\z//g;
        return $line;
    }
    return '' unless open my $fh, '-|', 'ssh-keygen', '-y', '-f', $path;
    my $line = <$fh> // '';
    close $fh;
    $line =~ s/\A\s+|\s+\z//g;
    return $line;
}

sub _ci_known_hosts_line {
    my ( $self, $host, $port, $raw ) = @_;
    return unless defined $raw;
    $raw =~ s/\r//g;
    $raw =~ s/\A\s+|\s+\z//g;
    return if $raw eq '' || $raw =~ /\n/ || $raw =~ /\A#/;
    my @tok = split /\s+/, $raw;
    if ( @tok >= 3 && $tok[1] =~ /\A(?:ssh|ecdsa|sk-ssh|sk-ecdsa)-[\w-]+\z/ ) {
        return join ' ', @tok[0, 1, 2];
    }
    if ( @tok >= 2 && $tok[0] =~ /\A(?:ssh|ecdsa|sk-ssh|sk-ecdsa)-[\w-]+\z/ ) {
        my $entry_host = ( $port && $port != 22 ) ? "[$host]:$port" : $host;
        return "$entry_host $tok[0] $tok[1]";
    }
    return;
}

sub _ci_fetch_host_key {
    my ( $self, $host, $port ) = @_;
    return unless defined $host && length $host;
    $port = $self->_ci_sftp_port($port);
    return unless open my $fh, '-|', 'ssh-keyscan', '-T', '10', '-p', $port, '-t', 'ed25519,ecdsa,rsa', $host;
    my @lines;
    while ( my $line = <$fh> ) {
        my $norm = $self->_ci_known_hosts_line( $host, $port, $line );
        push @lines, $norm if $norm;
    }
    close $fh;
    for my $prefer ( 'ssh-ed25519', 'ecdsa-', 'ssh-rsa' ) {
        for my $line (@lines) {
            return $line if $line =~ /\Q$prefer\E/;
        }
    }
    return $lines[0];
}

# One known_hosts line for this host and port. Accepts "ssh-ed25519 AAAA..."
# or a full known_hosts entry. Returns a 0600 file path, or undef.
sub _ci_pinned_known_hosts_file {
    my ( $self, $host, $port, $raw ) = @_;
    my $line = $self->_ci_known_hosts_line( $host, $port, $raw );
    return unless $line;
    my $old = umask 0077;
    my ( $fh, $path ) = tempfile( 'ci-known-hosts-XXXX', TMPDIR => 1, UNLINK => 0 );
    print $fh "$line\n";
    close $fh;
    chmod 0600, $path;
    umask $old;
    return $path;
}

sub _ci_sftp_put {
    my ( $self, $log, $local_path, $filename ) = @_;
    my $host     = $self->retrieve_data('host') // '';
    my $username = $self->retrieve_data('username') // '';
    my $password = $self->retrieve_data('password') // '';
    my $port     = $self->_ci_sftp_port( $self->retrieve_data('sftp_port') );
    my $identity = $self->retrieve_data('sftp_identity_file') // '';
    my $host_key = $self->retrieve_data('sftp_host_key') // '';
    $identity =~ s/\A\s+|\s+\z//g;
    my $directory = $ENV{CirriusImpact_SFTP_DIR} || '';
    my $have_key  = ( length $identity && -r $identity ) ? 1 : 0;
    my $have_pw   = length($password) ? 1 : 0;

    unless ( length $host && length $username && ( $have_pw || $have_key ) ) {
        $log->warn('CI - SFTP skipped: host, username, and a password or readable private key are required');
        return 0;
    }
    my $known = $self->_ci_pinned_known_hosts_file( $host, $port, $host_key );
    unless ($known) {
        $log->error('CI - SFTP refused: pin the server host key on the configure page before uploading');
        return 0;
    }

    my $ok = 0;
    try {
        my %opts = (
            host => $host,
            user => $username,
            port => $port,
            more => [
                '-o', 'StrictHostKeyChecking=yes',
                '-o', "UserKnownHostsFile=$known",
            ],
        );
        $opts{password} = $password if $have_pw;
        $opts{key_path} = $identity if $have_key;
        my $sftp = Net::SFTP::Foreign->new(%opts);
        $sftp->setcwd($directory) if $directory;
        my $remote = ( $directory ? "$directory/" : '' ) . $filename;
        $sftp->put( $local_path, $remote ) or die 'put failed: ' . $sftp->error;
        $log->info("CI - SFTP PUT $remote");
        $ok = 1;
    } catch {
        $log->warn("CI - SFTP FAILED: $_");
    };
    unlink $known if $known && -f $known;
    return $ok;
}

sub before_send_messages {
    my ($self, $params) = @_;

    my $is_cronjob = $0 =~ /process_message_queue\.pl$/;
    logaction('CirriusImpact', 'STARTED', undef, undef, 'cron') if $is_cronjob;

    if (ref($params->{type}) eq 'ARRAY' && grep(/^skip_CirriusImpact$/, @{ $params->{type} })) {
        logaction('CirriusImpact', 'SKIPPED', undef, undef, 'cron') if $is_cronjob;
        return;
    }

    my $test_mode = $ENV{CirriusImpact_TEST_MODE};
    my $verbose   = $ENV{CirriusImpact_VERBOSE} || $params->{verbose};

    my $library_name = C4::Context->preference('LibraryName') // '';
    (my $libname_sane = $library_name) =~ s/ /_/g;
    my $old_umask = umask 0077;
    my $dir       = tempdir( CLEANUP => 1 );
    umask $old_umask;
    chmod 0700, $dir if -d $dir;
    my $ts       = strftime("%Y-%m-%dT%H-%M-%S", gmtime(time()));
    my $filename = "$ts-Notices-$libname_sane.csv";
    my $realpath = "$dir/$filename";

    my $archive_dir = $self->retrieve_data('archive_dir') || $default_archive_dir;
    my $info        = {
        archive_dir  => $archive_dir,
        test_mode    => $test_mode,
        library_name => $libname_sane,
        timestamp    => $ts,
        filename     => $filename,
        filepath     => $realpath,
    };

    # Archive holds patron notice rows. Keep the directory private to the Koha user.
    $self->_ci_secure_directory($archive_dir) if $archive_dir;

    # Log4Perl example:
    # log4perl.logger.plugin.CirriusImpact = WARN, CIRRIUSIMPACT
    # log4perl.appender.CIRRIUSIMPACT=Log::Log4perl::Appender::File
    # log4perl.appender.CIRRIUSIMPACT.filename=/var/log/koha/kohadev/cirriusimpact.log
    # log4perl.appender.CIRRIUSIMPACT.mode=append
    # log4perl.appender.CIRRIUSIMPACT.layout=PatternLayout
    # log4perl.appender.CIRRIUSIMPACT.layout.ConversionPattern=[%d] [%p] %m%n
    # log4perl.appender.CIRRIUSIMPACT.utf8=1
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    $log->info("Running CirriusImpact before_send_messages hook");

    my $search_params = { status => 'pending', 
    content => { -like => '%CirriusImpact: yes%'},
    '-or' => [
        { letter_code => { -in => _odue_codes() } },
        { letter_code => { -in => _hold_codes() } },
        { letter_code => { -in => _predue_codes() } },
        { letter_code => { -in => _circulation_codes() } },
        { letter_code => { -in => _renewal_codes() } },
        { letter_code => { -in => _membership_codes() } },
    ]};
    my $other_params  = {};
    $other_params->{rows} = $params->{limit} if $params->{limit};

    $log->info("SEARCH PARAMETERS: " . Data::Dumper::Dumper($search_params));
    $log->info("OTHER PARAMETERS: " . Data::Dumper::Dumper($other_params));

    my @message_data;
    while (1) {
        my @messages = Koha::Notice::Messages->search($search_params, $other_params)->as_list;
        $log->info("FOUND " . scalar @messages . " MESSAGES TO PROCESS");
        last unless @messages;

        # Filter uses patron home branchcode — same value exported in CSV branch.
        # SMS transport requires branch sms; phone/outbound requires branch outbound.
        # sms/phone notices for disabled branch/services must NOT be left pending:
        # Koha's own send loop would hand them to the SMSSendDriver stub, which
        # either fails (driver missing) or falsely reports "sent" (stub driver).
        # Mark them failed with an explicit reason instead. Email is left pending
        # so Koha can deliver it natively.
        my @to_process;
        my @to_fail;
        for my $m (@messages) {
            my $branchcode = '';
            try {
                my $patron = Koha::Patrons->find( $m->borrowernumber );
                $branchcode = $patron->branchcode // '' if $patron;
            } catch { };
            my $transport = lc( $m->message_transport_type // '' );
            my $service =
                ( $transport eq 'sms' )   ? 'sms'
              : ( $transport eq 'phone' ) ? 'outbound'
              :                             '';
            my $allowed = 0;
            if ($service) {
                $allowed = $self->_ci_branch_service_enabled( $branchcode, $service );
            }
            elsif ( $transport eq 'email' || $transport eq 'whatsapp' ) {
                $allowed = 0;    # not offered
            }
            else {
                # Unknown transport: require any service on the branch
                $allowed = $self->_ci_branch_enabled($branchcode);
            }
            if ($allowed) {
                push @to_process, $m;
            }
            elsif ( $transport eq 'sms' || $transport eq 'phone' ) {
                push @to_fail, [ $m, $branchcode, $transport ];
            }
            else {
                $log->info(
                    "Leaving message "
                      . $m->id
                      . " pending — home branch '$branchcode' transport '$transport' "
                      . "not enabled for CirriusImpact"
                );
            }
        }

        unless ($test_mode) {
            for my $entry (@to_fail) {
                my ( $m, $branchcode, $transport ) = @$entry;
                my $reason = "CirriusImpact: branch '$branchcode' not enabled for $transport service";
                try {
                    $m->update( { status => 'failed', failure_code => $reason } );
                } catch {
                    $m->update( { status => 'failed' } );
                };
                $log->info( "Marked message " . $m->id . " failed — $reason" );
            }
        }

        if ( !@to_process ) {
            # Failed messages drop out of the next search, so re-query in case
            # this page was all disabled-branch notices with more waiting behind.
            next if @to_fail && !$test_mode;
            last;
        }
        $log->info( "PROCESSING " . scalar(@to_process) . " MESSAGES AFTER BRANCH FILTER" );

        unless ($test_mode) { $_->update({ status => 'deleted' }) for @to_process; }

        for my $m (@to_process) {
            $log->info("WORKING ON MESSAGE " . $m->id);
            my $content = $m->content // '';

            # Fix invalid YAML separators: replace ------ with ---
            # Koha sometimes concatenates multiple notices with ------
            $content =~ s/------/---/g;

            my @yamls = $self->_load_cirriusimpact_yaml_documents($content, $log, $m->id);

            @yamls = ({ 'CirriusImpact' => 'yes' }) unless @yamls;

            my $yaml_doc_index = 0;
            for my $yaml (@yamls) {
                next unless ref($yaml) eq 'HASH' && ($yaml->{CirriusImpact} // '') eq 'yes';

                my $data = {};
                $data->{message_type} = {
                    letter_code => $m->letter_code,
                    message_id  => $m->id,
                    yaml_doc_index => $yaml_doc_index,  # Track which YAML doc this is
                    time_queued => $m->time_queued,
                    transport   => $m->message_transport_type,
                    queue_content => $m->content // '',
                };
                $yaml_doc_index++;
                $data->{message} = $self->scrub_message($m->unblessed);

                my $patron;
                try {
                    if ($yaml->{patron}) { $patron = Koha::Patrons->find($yaml->{patron}); }
                    else { $patron = Koha::Patrons->find($m->borrowernumber); }
                    $data->{patron} = $self->scrub_patron($patron->unblessed) if $patron;
                } catch { };

                # Holds (for titles/pickup library)
                if ($yaml->{hold}) {
                    my $hold = Koha::Holds->find($yaml->{hold});
                    _add_hold($self, $data, $hold);
                }
                if ($yaml->{holds}) {
                    for my $hid (_ci_id_list($yaml->{holds})) { my $hold = Koha::Holds->find($hid); _add_hold($self, $data, $hold); }
                }

                # Library context (for phone/name)
                unless ($data->{library}) {
                    try {
                        if ($patron && $patron->branchcode) {
                            my $lib = Koha::Libraries->find($patron->branchcode);
                            if ($lib) {
                                my $raw = $lib->unblessed;
                                $data->{library} = { %$raw, name => $raw->{branchname}, code => $raw->{branchcode}, phone => $raw->{branchphone} };
                            }
                        } else {
                            $data->{library} = { name => $library_name };
                        }
                    } catch { };
                }

                my $ci_items = eval { $self->_ci_resolve_item_list($yaml) } || [];
                if (@$ci_items) {
                    $data->{ci} = $self->_ci_item_summary($ci_items);
                    $data->{message_type}->{ci_combined} = $data->{ci}->{count};
                }

                my $ctx = { %$data, message_id => $m->id };

                my $enable_sms   = $self->retrieve_data('enable_sms')   ? 1 : 0;
                my $enable_phone = $self->retrieve_data('enable_phone') ? 1 : 0;
                my $enable_email = $self->retrieve_data('enable_email') ? 1 : 0;
                my $enable_whatsapp = $self->retrieve_data('enable_whatsapp') ? 1 : 0;
                
                my $transport = lc($m->message_transport_type // '');

                my $yaml_has_sms  = (defined $yaml->{sms_text} || defined $yaml->{sms_to_numbers} || defined $yaml->{sms_to} || defined $yaml->{sms_reference} || (ref($yaml->{sms})||'') eq 'HASH');
                my $yaml_has_call = (defined $yaml->{call_script} || defined $yaml->{call_to_numbers} || defined $yaml->{call_to} || defined $yaml->{call_reference} || (ref($yaml->{call})||'') eq 'HASH');
                my $yaml_has_email = (defined $yaml->{email_subject} || defined $yaml->{email_to} || (ref($yaml->{email})||'') eq 'HASH');
                my $yaml_has_whatsapp = (defined $yaml->{whatsapp_text} || defined $yaml->{whatsapp_to} || (ref($yaml->{whatsapp})||'') eq 'HASH');

                # Process all message types - removed transport filtering
                # ---- SMS (nested or flat)
                if ($transport eq 'sms' || $yaml_has_sms) {

        # meta (ensure letter_code/message_id are present from message_type)
        my $letter_code = $data->{message_type}->{letter_code};
        my $message_id  = $data->{message_type}->{message_id};
        $data->{sms}->{meta} = {
            letter_code => $letter_code,
            message_id  => $message_id,
        };

        # Support WhatsApp as an alternate SMS-style section
        my $using_whatsapp = 0;
        my $wh_map  = (ref($yaml->{whatsapp}) eq 'HASH') ? $yaml->{whatsapp} : {};
        my $sms_map = (ref($yaml->{sms})       eq 'HASH') ? $yaml->{sms}       : {};
        my $map     = (keys %$wh_map) ? do { $using_whatsapp = 1; $wh_map } : $sms_map;

        # Inputs (flat overrides take precedence over nested map)
        my $sms_text_in = defined $yaml->{sms_text}      ? $yaml->{sms_text}      : $map->{text};
        my $sms_ref_in  = defined $yaml->{sms_reference} ? $yaml->{sms_reference} : $map->{reference};
        my $sms_to_in   = defined $yaml->{sms_to}        ? $yaml->{sms_to}        : ($map->{to_numbers} // $map->{to});

        # --- text
        if (defined $sms_text_in && $sms_text_in ne '') {
            $data->{sms}->{text} = $self->_expand_template($sms_text_in, $data, $yaml);
        } else {
            $data->{sms}->{text} = '';
        }

        # --- reference
        if (defined $sms_ref_in && $sms_ref_in ne '') {
            $data->{sms}->{reference} = $self->_expand_template($sms_ref_in, $data, $yaml);
        } else {
            $data->{sms}->{reference} = '';
        }

        # --- recipients
        my @to_numbers = ();
        if (defined $sms_to_in && $sms_to_in ne '') {
            my $expanded = $self->_expand_template($sms_to_in, $data, $yaml);
            @to_numbers = grep { $_ ne '' } split(/\s*,\s*|\s+/, $expanded);
        } else {
            # default fallback: patron smsalertnumber then phone
            push @to_numbers, grep { $_ && $_ ne '' } (
                $data->{patron}->{smsalertnumber},
                $data->{patron}->{phone}
            );
        }
        $data->{sms}->{to_numbers} = \@to_numbers;
       # --- Ensure unique recipients (dedupe to_numbers)
if (ref $data->{sms}->{to_numbers} eq 'ARRAY') {
    my %seen;
    my @uniq = grep { !$seen{$_}++ } @{ $data->{sms}->{to_numbers} };
    $data->{sms}->{to_numbers} = \@uniq;
}

# --- Backfill ODUE, CHECKOUT, CHECKIN, PREDUE, and additional message types IDs/title/date if YAML couldn't provide them
eval { $self->_ci_apply_item_list_to_sections($data) };
eval { $self->_ci_backfill_odue_identifiers($data) };
eval { $self->_ci_backfill_checkout_identifiers($data) };
eval { $self->_ci_backfill_checkin_identifiers($data) };
eval { $self->_ci_backfill_predue_identifiers($data) };
eval { $self->_ci_backfill_additional_identifiers($data) };

# --- Fill SMS text if still blank (letter-aware fallback; ODUE wording only for overdue notices)
$self->_ci_apply_transport_fallback_text(
    $data, $data->{message_type}->{letter_code} // $m->letter_code, 'sms'
);

        # ---- Merge additional keys from YAML 'sms' into $data->{sms}
        # We already handled text/reference/to/to_numbers above, so skip those
        if (ref($yaml->{sms}) eq 'HASH') {
            my $sms_map = $yaml->{sms};
            my %rendered;
            for my $k (keys %{$sms_map}) {
                next if $k =~ /^(text|reference|to|to_numbers)$/;  # already handled
                my $val = $sms_map->{$k};
                # Render scalar templates (ignore nested structures here)
                if (!ref($val)) {
                    my $out = eval { $self->_expand_template($val, $data, $yaml) };
                    $out = $val if $@;  # fall back to raw if rendering fails
                    $rendered{$k} = $out;
                }
            }
            # Non-destructive merge (don't clobber anything already set)
            for my $k (keys %rendered) {
                $data->{sms}{$k} = $rendered{$k} if !defined $data->{sms}{$k};
            }
        }

        # ---- With IDs merged, try to enrich/fill title from Koha
        # (_ci_fill_titles should safely no-op if nothing to fill)
        if ($self->can('_ci_fill_titles')) {
            eval { $self->_ci_fill_titles($data) };
        }
        # ---- Merge additional flat export fields into the active transport (here: SMS/WhatsApp)
        {
            my $msgt = $data->{message_type} || {};
            my $pat  = $data->{patron}       || {};
            my $lib  = $data->{library}      || {};
            my $hold0   = (ref($data->{holds}) eq 'ARRAY' && @{$data->{holds}}) ? $data->{holds}->[0] : undef;
            my $h_hold  = ($hold0 && ref($hold0->{hold})   eq 'HASH') ? $hold0->{hold}   : {};
            my $h_biblio= ($hold0 && ref($hold0->{biblio}) eq 'HASH') ? $hold0->{biblio} : {};

            my $transport = lc($msgt->{transport} // '');
            my $letter_code = $msgt->{letter_code} || '';
	    # With IDs merged (or not), make sure ODUE, CHECKOUT, CHECKIN, PREDUE, and additional message types have identifiers + title/date
		eval { $self->_ci_apply_item_list_to_sections($data) };
		eval { $self->_ci_backfill_odue_identifiers($data) };
		eval { $self->_ci_backfill_checkout_identifiers($data) };
		eval { $self->_ci_backfill_checkin_identifiers($data) };
		eval { $self->_ci_backfill_predue_identifiers($data) };
		eval { $self->_ci_backfill_additional_identifiers($data) };
    
            my $commType  = $transport eq 'phone' ? 'V'
                          : $transport eq 'email' ? 'E'
                          : $transport eq 'sms'   ? 'T'
                          : '';
            $commType = 'W' if $using_whatsapp;

            my %mf = (
                msgid              => defined $h_hold->{reserve_id}       ? $h_hold->{reserve_id}       : '',
                commType           => $commType,
                language           => _ci_normalize_language($pat->{lang}),
                # Get notification type and level from configurable mapping
                notificationType   => $self->_get_notification_type_and_level($msgt->{letter_code})->{type} || '',
                notificationLevel  => $self->_get_notification_type_and_level($msgt->{letter_code})->{level} || '',
                patronBarCode      => defined $pat->{cardnumber}          ? $pat->{cardnumber}          : '',
                STAB_userSaluation => _get_patron_title($pat),
                patronFirstName    => defined $pat->{firstname}           ? $pat->{firstname}           : '',
                patronLastName     => defined $pat->{surname}             ? $pat->{surname}             : '',
                phone              => defined $pat->{smsalertnumber}      ? $pat->{smsalertnumber}      : '',
                email              => defined $pat->{email}               ? $pat->{email}               : '',
                branch             => defined $lib->{code}                ? $lib->{code}                : '',
                branchname         => defined $lib->{name}                ? $lib->{name}                : '',
                itemsID            => defined $h_hold->{itemnumber}       ? $h_hold->{itemnumber}       : '',
                biblionumber       => defined $h_hold->{biblionumber}     ? $h_hold->{biblionumber}     : '',
                date               => $self->_format_date(defined $h_hold->{notificationdate} ? $h_hold->{notificationdate} : ''),
                title              => defined $h_biblio->{title}          ? $h_biblio->{title}          : '',
                DeliveryOptionID   => '',
                LanguageID         => '',
                NotificationTypeID => '',
                ReportingOrgID     => '',
                PatronID           => defined $pat->{borrowernumber}      ? $pat->{borrowernumber}      : '',
                ItemRecordID       => '',
                RequestID          => defined $h_hold->{reserve_id}       ? $h_hold->{reserve_id}       : '',
                PickupAreaDescription => '',
                # TxnID carries message_queue.message_id for CirriusImpact status callbacks (RequestID may be reserve_id).
                TxnID              => defined $data->{message_type}->{message_id} ? $data->{message_type}->{message_id} : '',
                AccountBalance     => '',
                # kohaNotificationType is the Koha letter code (moved to end)
                kohaNotificationType => defined $msgt->{letter_code}        ? $msgt->{letter_code}        : '',
            );
            
            use Data::Dumper;
            warn "CI SMS after merge: " . Dumper($data->{sms});

            while (my ($k,$v) = each %mf) {
                # Replace undefined OR empty string values
                $data->{sms}->{$k} = $v if (!defined $data->{sms}->{$k} || $data->{sms}->{$k} eq '');
            }
            
            # Debug: Show SMS data after merge
            warn "CI SMS FINAL: " . Dumper($data->{sms}) if $data->{sms};
        }

        # ---- If WhatsApp YAML was used, move populated SMS struct under 'whatsapp' and remove 'sms' (strict)
        if ($using_whatsapp) {
            $data->{whatsapp} //= {};
            for my $k (keys %{ $data->{sms} || {} }) {
                $data->{whatsapp}->{$k} = $data->{sms}->{$k} if !exists $data->{whatsapp}->{$k};
            }
            delete $data->{sms};
        }
    }

                # ---- CALL (nested or flat)
                if ($transport eq 'phone' || $yaml_has_call) {
                    $data->{call} //= {};
                    $data->{call}->{meta} //= { letter_code => $m->letter_code, message_id => $m->id };

                    my $call_map = (eval { ref($yaml->{call}) eq 'HASH' } ) ? $yaml->{call} : {};
                    my $call_script_in = defined $yaml->{call_script} ? $yaml->{call_script} : $call_map->{script};
                    my $call_ref_in    = defined $yaml->{call_reference} ? $yaml->{call_reference} : $call_map->{reference};
                    my $call_to_in     = defined $yaml->{call_to_numbers} ? $yaml->{call_to_numbers} : (defined $yaml->{call_to} ? $yaml->{call_to} : $call_map->{to_numbers});

                    if (defined $call_script_in) {
                        my $rendered = $self->_render_tpl($call_script_in, $ctx);
                        $data->{call}->{script} = defined $rendered ? $rendered : $call_script_in;
                    } else {
                        $data->{call}->{script} //= '';
                    }

                    if (defined $call_ref_in) {
                        my $rendered = $self->_render_tpl($call_ref_in, $ctx);
                        $data->{call}->{reference} = defined $rendered ? $rendered : $call_ref_in;
                    } else {
                        $data->{call}->{reference} //= '';
                    }

                    if (defined $call_to_in) {
                        my $rendered = $self->_render_tpl($call_to_in, $ctx);
                        $data->{call}->{to_numbers} = defined $rendered ? $rendered : $call_to_in;
                        # Also store in phone field for CSV compatibility
                        $data->{call}->{phone} = $data->{call}->{to_numbers};
                    
                    # Merge any additional fields under call:
                    my $rendered_call_map = eval { $self->_render_any($call_map, $ctx) } // $call_map;
                    for my $k (keys %$rendered_call_map) {
                        next if $k =~ /^(script|reference|to_numbers)$/;
                        $data->{call}->{$k} = $rendered_call_map->{$k};
                    }
                } else {
                        $data->{call}->{to_numbers} //= ($patron && $patron->phone) ? [ $patron->phone ] : [];
                    }
                    
                    # Backfill CALL section data after it's created
                    eval { $self->_ci_apply_item_list_to_sections($data) };
                    eval { $self->_ci_backfill_odue_identifiers($data) };
                    eval { $self->_ci_backfill_checkout_identifiers($data) };
                    eval { $self->_ci_backfill_checkin_identifiers($data) };
                    eval { $self->_ci_backfill_predue_identifiers($data) };
                    eval { $self->_ci_backfill_additional_identifiers($data) };
                    $self->_ci_apply_transport_fallback_text(
                        $data, $data->{message_type}->{letter_code} // $m->letter_code, 'phone'
                    );
                }

                # ---- EMAIL (nested or flat)
                if ($transport eq 'email' || $yaml_has_email) {
                    $data->{email} //= {};
                    $data->{email}->{meta} //= { letter_code => $m->letter_code, message_id => $m->id };

                    my $email_map = (eval { ref($yaml->{email}) eq 'HASH' } ) ? $yaml->{email} : {};
                    my $email_subject_in = defined $yaml->{email_subject} ? $yaml->{email_subject} : $email_map->{subject};
                    my $email_to_in = defined $yaml->{email_to} ? $yaml->{email_to} : $email_map->{to};
                    my $email_body_in = defined $yaml->{email_body} ? $yaml->{email_body} : $email_map->{body};

                    if (defined $email_subject_in) {
                        my $rendered = $self->_render_tpl($email_subject_in, $ctx);
                        $data->{email}->{subject} = defined $rendered ? $rendered : $email_subject_in;
                    } else {
                        $data->{email}->{subject} //= '';
                    }

                    if (defined $email_to_in) {
                        $data->{email}->{to} = $self->_render_tpl($email_to_in, $ctx);
                    } else {
                        $data->{email}->{to} //= ($patron && $patron->email) ? $patron->email : '';
                    }

                    if (defined $email_body_in) {
                        my $rendered = $self->_render_tpl($email_body_in, $ctx);
                        $data->{email}->{body} = defined $rendered ? $rendered : $email_body_in;
                    } else {
                        $data->{email}->{body} //= '';
                    }

                    # Merge any additional fields under email:
                    my $rendered_email_map = eval { $self->_render_any($email_map, $ctx) } // $email_map;
                    for my $k (keys %$rendered_email_map) {
                        next if $k =~ /^(subject|to|body)$/;
                        $data->{email}->{$k} = $rendered_email_map->{$k};
                    }
                    
                    # Backfill EMAIL section data after it's created
                    eval { $self->_ci_apply_item_list_to_sections($data) };
                    eval { $self->_ci_backfill_odue_identifiers($data) };
                    eval { $self->_ci_backfill_checkout_identifiers($data) };
                    eval { $self->_ci_backfill_checkin_identifiers($data) };
                    eval { $self->_ci_backfill_predue_identifiers($data) };
                    eval { $self->_ci_backfill_additional_identifiers($data) };
                }

                # ---- WHATSAPP (nested or flat)
                if ($transport eq 'whatsapp' || $yaml_has_whatsapp) {
                    $data->{whatsapp} //= {};
                    $data->{whatsapp}->{meta} //= { letter_code => $m->letter_code, message_id => $m->id };

                    my $whatsapp_map = (eval { ref($yaml->{whatsapp}) eq 'HASH' } ) ? $yaml->{whatsapp} : {};
                    my $whatsapp_text_in = defined $yaml->{whatsapp_text} ? $yaml->{whatsapp_text} : $whatsapp_map->{text};
                    my $whatsapp_to_in = defined $yaml->{whatsapp_to} ? $yaml->{whatsapp_to} : $whatsapp_map->{to};

                    if (defined $whatsapp_text_in) {
                        my $rendered = $self->_render_tpl($whatsapp_text_in, $ctx);
                        $data->{whatsapp}->{text} = defined $rendered ? $rendered : $whatsapp_text_in;
                    } else {
                        $data->{whatsapp}->{text} //= '';
                    }

                    if (defined $whatsapp_to_in) {
                        $data->{whatsapp}->{to} = $self->_render_tpl($whatsapp_to_in, $ctx);
                    } else {
                        $data->{whatsapp}->{to} //= ($patron && $patron->smsalertnumber) ? $patron->smsalertnumber : '';
                    }

                    # Merge any additional fields under whatsapp:
                    my $rendered_whatsapp_map = eval { $self->_render_any($whatsapp_map, $ctx) } // $whatsapp_map;
                    for my $k (keys %$rendered_whatsapp_map) {
                        next if $k =~ /^(text|to)$/;
                        $data->{whatsapp}->{$k} = $rendered_whatsapp_map->{$k};
                    }
                    
                    # Backfill WHATSAPP section data after it's created
                    eval { $self->_ci_apply_item_list_to_sections($data) };
                    eval { $self->_ci_backfill_odue_identifiers($data) };
                    eval { $self->_ci_backfill_checkout_identifiers($data) };
                    eval { $self->_ci_backfill_checkin_identifiers($data) };
                    eval { $self->_ci_backfill_predue_identifiers($data) };
                    eval { $self->_ci_backfill_additional_identifiers($data) };
                }

                # ODUE suppression: skip phone if patron has SMS or Email (config-gated)
                # Check for all ODUE variants (ODUE, ODUE2, ODUE3, etc.)
                # This must happen AFTER all transport sections are created
                my $check_letter_code = $data->{message_type}->{letter_code} || ($data->{call} && $data->{call}->{meta} && $data->{call}->{meta}->{letter_code}) || '';
                if (($transport||'') eq 'phone' && ($check_letter_code||'') =~ /^ODUE/) {
                    my $pid = $data->{PatronID} || ($data->{call} && $data->{call}->{PatronID}) || ($data->{sms} && $data->{sms}->{PatronID});
                    if ($self->_ci_should_suppress_phone_for_odue($pid)) {
                        delete $data->{call};
                        $log->info("ODUE suppression: Deleted phone call for patron $pid (has SMS or Email)");
                    }
                }

                # Order sections
                
                # ---- Additional flat export fields (JSON) ----
                # Build a flattened "export_fields" block as requested.
                my $mf = {};

                # Helpers to read from nested structs safely
                my $pat  = $data->{patron} || {};
                my $lib  = $data->{library} || {};
                my $msgt = $data->{message_type} || {};
                my $hold0 = do {
                    my $h;
                    if (ref($data->{holds}) eq 'ARRAY' && @{$data->{holds}}) { $h = $data->{holds}->[0]; }
                    $h;
                };
                my $h_hold   = ($hold0 && ref($hold0->{hold})   eq 'HASH') ? $hold0->{hold}   : {};
                my $h_biblio = ($hold0 && ref($hold0->{biblio}) eq 'HASH') ? $hold0->{biblio} : {};

                # commType mapping: V=phone, E=email, T=sms
                my $commType  = $transport eq 'phone' ? 'V' :
                                $transport eq 'email' ? 'E' :
                                $transport eq 'sms'   ? 'T' : '';

                $mf->{msgid}              = defined $h_hold->{reserve_id}       ? $h_hold->{reserve_id}       : '';
                $mf->{commType}           = $commType;
                $mf->{language}           = _ci_normalize_language($pat->{lang});
                # Get notification type and level from configurable mapping
                $mf->{notificationType}   = $self->_get_notification_type_and_level($msgt->{letter_code})->{type} || '';
                $mf->{notificationLevel}  = $self->_get_notification_type_and_level($msgt->{letter_code})->{level} || '';

                $mf->{patronBarCode}      = defined $pat->{cardnumber}          ? $pat->{cardnumber}          : '';
                $mf->{STAB_userSaluation} = _get_patron_title($pat);
                $mf->{patronFirstName}    = defined $pat->{firstname}           ? $pat->{firstname}           : '';
                $mf->{patronLastName}     = defined $pat->{surname}             ? $pat->{surname}             : '';
                # Use appropriate phone field based on transport type
                $mf->{phone}              = $transport eq 'phone' 
                                            ? (defined $pat->{phone} ? $pat->{phone} : (defined $pat->{smsalertnumber} ? $pat->{smsalertnumber} : ''))
                                            : (defined $pat->{smsalertnumber} ? $pat->{smsalertnumber} : (defined $pat->{phone} ? $pat->{phone} : ''));
                $mf->{email}              = defined $pat->{email}               ? $pat->{email}               : '';

                $mf->{branch}             = defined $lib->{code}                ? $lib->{code}                : '';
                $mf->{branchname}         = defined $lib->{name}                ? $lib->{name}                : '';

                $mf->{itemsID}            = defined $h_hold->{biblionumber}     ? $h_hold->{biblionumber}     : '';
                $mf->{date}               = $self->_format_date(defined $h_hold->{notificationdate} ? $h_hold->{notificationdate} : '');
                $mf->{title}              = defined $h_biblio->{title}          ? $h_biblio->{title}          : '';

                $mf->{DeliveryOptionID}   = '';
                $mf->{LanguageID}         = '';
                # Get notification type from configurable mapping
                $mf->{NotificationTypeID} = $self->_get_notification_type_and_level($msgt->{letter_code})->{type} || '';
                $mf->{ReportingOrgID}     = '';

                $mf->{PatronID}           = defined $pat->{borrowernumber}      ? $pat->{borrowernumber}      : '';
                $mf->{ItemRecordID}       = '';
                $mf->{RequestID}          = defined $h_hold->{reserve_id}       ? $h_hold->{reserve_id}       : '';
                $mf->{TxnID}              = defined $data->{message_type}->{message_id} ? $data->{message_type}->{message_id} : '';

                
# Merge into the transport section so it appears in-order without changing section_order
my $is_phone_transport = ($transport || '') eq 'phone';
my $is_sms_transport = ($transport || '') eq 'sms';
my $is_email_transport = ($transport || '') eq 'email';
my $is_whatsapp_transport = ($transport || '') eq 'whatsapp';
my $target = $is_phone_transport ? 'call' : ($is_sms_transport ? 'sms' : ($is_email_transport ? 'email' : ($is_whatsapp_transport ? 'whatsapp' : 'message')));
$data->{$target} //= {};
for my $k (keys %$mf) {
    $data->{$target}->{$k} //= $mf->{$k};
}

                # Debug: Show all transport data after merge
                use Data::Dumper;
                warn "CI CALL/PHONE after merge: " . Dumper($data->{call}) if $data->{call};
                warn "CI EMAIL after merge: " . Dumper($data->{email}) if $data->{email};
                warn "CI WHATSAPP after merge: " . Dumper($data->{whatsapp}) if $data->{whatsapp};

                # Ensure all comm types are fully populated (title/branch/phone, etc.)
                $self->_ci_postfill_all($data);
                # Keep all transport blocks for CSV export - no filtering

		# ---- NEST COMM BLOCKS UNDER message_type, CLEAN UP TOP LEVEL ----
		# Ensure structure scaffolding
		$data->{message_type} //= {};
		
		# Move any remaining comm blocks (only one should remain after pruning) under message_type
		for my $chan (qw(sms call email whatsapp)) {
		    if (exists $data->{$chan} && ref $data->{$chan} eq 'HASH') {
		        $data->{message_type}{$chan} = delete $data->{$chan};
		    }
		}
		
		# Drop top-level patron and message per new export schema
		delete $data->{patron};
		delete $data->{message};
		
		# Optional: if you also stored library/biblio/holds and want a minimal payload,
		# you can drop them here too — otherwise keep them if the downstream needs them.
		# delete $data->{library};
		# delete $data->{biblio};
		# delete $data->{holds};
		# ---------------------------------------------------------------

                my $order = $self->retrieve_data('section_order') || 'message_type,patron,items,call,whatsapp,sms,message';
                my @sections = map { s/^\s+|\s+$//gr } split /,/, $order;
                @sections = grep { exists $data->{$_} } @sections;
                my %ordered; @ordered{@sections} = @{$data}{@sections};
                push @message_data, \%ordered;

                # Mark each message as 'transmitted' once it has been added to
                # the outbound CSV payload. The CirriusImpact remote service is
                # expected to call back into the plugin REST API (see
                # Koha::Plugin::Com::CirriusImpact::API) to flip the status to
                # 'inprogress', 'sent', or 'failed' once delivery is underway or complete.
                unless ($test_mode) { $m->update({ status => 'transmitted' }); }
            }

            $log->info("FINISHED PROCESSING MESSAGE " . $m->id);
        }
        # Test mode leaves statuses untouched, so the same page would be fetched forever.
        last if $test_mode;
    }

    # ODUE suppression: Remove phone messages if corresponding SMS messages exist
    # This checks across all messages after collection
    my @filtered_message_data;
    my %sms_odue_by_patron;  # Track which patrons have SMS ODUE messages
    
    # First pass: identify patrons with SMS ODUE messages and their original transport
    for my $msg (@message_data) {
        my $mt = $msg->{message_type} || {};
        my $original_transport = $mt->{transport} || '';  # Original Koha message transport
        
        if ($mt->{sms}) {
            my $letter_code = $mt->{sms}->{meta}->{letter_code} || $mt->{sms}->{notificationType} || '';
            my $patron_id = $mt->{sms}->{PatronID} || '';
            if ($letter_code =~ /^ODUE/ && $patron_id) {
                $sms_odue_by_patron{$patron_id}{$letter_code} = $original_transport;  # Store original transport
            }
        }
    }
    
    # Second pass: filter out duplicate ODUE messages - keep only the originally requested transport
    for my $msg (@message_data) {
        my $mt = $msg->{message_type} || {};
        my $should_skip = 0;
        my $original_transport = $mt->{transport} || '';
        
        # Check if this is a phone ODUE message
        if ($mt->{call}) {
            my $letter_code = $mt->{call}->{meta}->{letter_code} || $mt->{call}->{notificationType} || '';
            my $patron_id = $mt->{call}->{PatronID} || '';
            
            $log->info("Checking phone message: letter_code=$letter_code, patron_id=$patron_id, original_transport=$original_transport");
            
            if ($letter_code =~ /^ODUE/ && $patron_id) {
                $log->info("Phone message is ODUE for patron $patron_id");
                
                # Check if suppression config is enabled
                my $cfg = eval { $self->retrieve_data } || {};
                my $suppress_enabled = 1;  # Default ON
                if ($cfg && ref($cfg) eq 'HASH') {
                    my $flag = $cfg->{skip_odue_if_other_if_sms_or_email};
                    $suppress_enabled = $flag if defined $flag;
                }
                
                $log->info("Suppression config enabled: $suppress_enabled");
                
                if ($suppress_enabled && $original_transport eq 'phone') {
                    # Check if there's an SMS ODUE message for this patron that was originally requested as SMS
                    $log->info("Checking for SMS ODUE messages for patron $patron_id");
                    for my $lc (keys %{$sms_odue_by_patron{$patron_id} || {}}) {
                        my $sms_orig_transport = $sms_odue_by_patron{$patron_id}{$lc};
                        $log->info("Found SMS ODUE message with letter_code: $lc, original_transport: $sms_orig_transport");
                        if ($lc =~ /^ODUE/ && $sms_orig_transport eq 'sms') {
                            $should_skip = 1;
                            $log->info("ODUE suppression: Skipping phone message for patron $patron_id (has SMS ODUE message $lc)");
                            last;
                        }
                    }
                } else {
                    $log->info("Suppression not applicable: config=$suppress_enabled, transport=$original_transport");
                }
            }
        }
        
        push @filtered_message_data, $msg unless $should_skip;
    }
    
    # Generate CSV output instead of JSON
    my $csv_data = $self->_generate_csv_output(\@filtered_message_data);

    if ($archive_dir) {
        my $archive_path = $archive_dir . "/$filename";
        $self->_ci_write_private_file( $archive_path, $csv_data );
        $log->info("CI - FILE WRITTEN TO $archive_path");
        $self->_ci_prune_archive( $archive_dir, $log );
    }

    unless ($test_mode) {
        $self->_ci_write_private_file( $realpath, $csv_data );
        $log->info("CI - FILE WRITTEN TO $realpath");
        $self->_ci_sftp_put( $log, $realpath, $filename );
        unlink $realpath if -f $realpath;
    };

    logaction('CirriusImpact','DONE',               undef, undef, 'cron') if $is_cronjob;
    logaction('CirriusImpact','MESSAGES_PROCESSED', undef, JSON->new->pretty->encode($info), 'cron') if $is_cronjob;
}

sub _odue_codes {
    my $dbh = C4::Context->dbh;
    my $letter1 = $dbh->selectcol_arrayref(q{SELECT DISTINCT(letter1) FROM overduerules});
    my $letter2 = $dbh->selectcol_arrayref(q{SELECT DISTINCT(letter2) FROM overduerules});
    my $letter3 = $dbh->selectcol_arrayref(q{SELECT DISTINCT(letter3) FROM overduerules});
    my @codes = ( 'ODUE', 'ODUE2', 'ODUE3', @$letter1, @$letter2, @$letter3 );
    return _with_ci_letter_variants( grep { defined $_ && length $_ } @codes );
}

# Stock codes plus CODE-CI variants from install_message_templates.pl --ci-templates
sub _with_ci_letter_variants {
    my (@codes) = @_;
    my @out;
    my %seen;
    for my $c (@codes) {
        next unless defined $c && length $c;
        for my $v ( $c, "$c-CI" ) {
            next if $seen{$v}++;
            push @out, $v;
        }
    }
    return \@out;
}

# CHECKOUT-CI / HOLD-CI → CHECKOUT / HOLD for mapping and fallbacks
sub _ci_base_letter_code {
    my ($letter_code) = @_;
    my $lc = uc( $letter_code // '' );
    $lc =~ s/-CI\z//;
    return $lc;
}

sub _hold_codes {
    # Return common hold-related letter codes that should be processed
    return _with_ci_letter_variants(
        'HOLD',             'HOLDDGST',         'HOLDPLACED',
        'HOLDPLACED_PATRON', 'HOLD_CHANGED',     'HOLD_REMINDER',
        'HOLD_CHANGEDGST',  'HOLD_REMINDERGST',  'HOLDPLACEDGST',
        'HOLDPLACED_PATRONGST', 'HOLD_SLIP'
    );
}

sub _predue_codes {
    # Return pre-due notice letter codes that should be processed
    return _with_ci_letter_variants( 'PREDUE', 'PREDUEDGST', 'DUE', 'DUEDGST' );
}

sub _circulation_codes {
    # Return circulation-related letter codes (item checkout/checkin) that should be processed
    return _with_ci_letter_variants( 'CHECKOUT', 'CHECKIN' );
}

sub _renewal_codes {
    # Return renewal-related letter codes that should be processed
    return _with_ci_letter_variants( 'RENEWAL', 'AUTO_RENEWALS', 'AUTO_RENEWALS_DGST' );
}

sub _membership_codes {
    # Return membership/account-related letter codes that should be processed
    # (account expiring/renewed/welcome notifications)
    return _with_ci_letter_variants( 'MEMBERSHIP_EXPIRY', 'MEMBERSHIP_RENEWED', 'WELCOME' );
}

sub _get_notification_type_and_level {
    my ( $self, $letter_code ) = @_;

    # Load notification mapping from configurable YAML file
    my $mapping = $self->_load_notification_mapping();
    my $lc      = _ci_base_letter_code($letter_code);

    return $mapping->{$lc} || $mapping->{$letter_code} || { type => 0, level => 0 };
}

# Format date to %d/%m/%Y format
sub _format_date {
    my ($self, $date_string) = @_;
    return '' unless $date_string;
    
    # If it's already in the correct format, return as-is
    if ($date_string =~ /^\d{2}\/\d{2}\/\d{4}$/) {
        return $date_string;
    }
    
    # Try to parse various date formats and convert to dd/mm/yyyy
    my $formatted_date = '';
    
    # Handle MySQL date format (YYYY-MM-DD)
    if ($date_string =~ /^(\d{4})-(\d{2})-(\d{2})/) {
        $formatted_date = sprintf("%02d/%02d/%04d", $3, $2, $1);
    }
    # Handle MySQL datetime format (YYYY-MM-DD HH:MM:SS)
    elsif ($date_string =~ /^(\d{4})-(\d{2})-(\d{2})\s/) {
        $formatted_date = sprintf("%02d/%02d/%04d", $3, $2, $1);
    }
    # Handle other common formats
    elsif ($date_string =~ /^(\d{1,2})\/(\d{1,2})\/(\d{4})$/) {
        $formatted_date = sprintf("%02d/%02d/%04d", $1, $2, $3);
    }
    # If we can't parse it, return the original string
    else {
        $formatted_date = $date_string;
    }
    
    return $formatted_date;
}

# --- Notice dates (v1.3.6) ---------------------------------------------------
#
# Patron-facing dates follow Koha's dateformat preference, exactly like $KohaDates:
# us MM/DD/YYYY, metric DD/MM/YYYY, dmydot DD.MM.YYYY, iso YYYY-MM-DD. Voice scripts
# speak the month name instead. The export "date" column stays DD/MM/YYYY (_format_date).

my @CI_MONTHS = (
    undef,
    { eng => 'January',   spa => 'enero',      fre => 'janvier' },
    { eng => 'February',  spa => 'febrero',    fre => 'fevrier' },
    { eng => 'March',     spa => 'marzo',      fre => 'mars' },
    { eng => 'April',     spa => 'abril',      fre => 'avril' },
    { eng => 'May',       spa => 'mayo',       fre => 'mai' },
    { eng => 'June',      spa => 'junio',      fre => 'juin' },
    { eng => 'July',      spa => 'julio',      fre => 'juillet' },
    { eng => 'August',    spa => 'agosto',     fre => 'aout' },
    { eng => 'September', spa => 'septiembre', fre => 'septembre' },
    { eng => 'October',   spa => 'octubre',    fre => 'octobre' },
    { eng => 'November',  spa => 'noviembre',  fre => 'novembre' },
    { eng => 'December',  spa => 'diciembre',  fre => 'decembre' },
);

sub _ci_dateformat {
    my $pref = lc( eval { C4::Context->preference('dateformat') } // '' );
    return $pref =~ /^(?:us|metric|iso|dmydot)$/ ? $pref : 'us';
}

sub _ci_valid_ymd {
    my ( $y, $m, $d ) = @_;
    return 0 unless $m >= 1 && $m <= 12 && $d >= 1;
    my @dim = ( 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 );
    my $max = $dim[$m];
    $max = 29 if $m == 2 && ( ( $y % 4 == 0 && $y % 100 != 0 ) || $y % 400 == 0 );
    return $d <= $max;
}

# (y, m, d) from a Koha value: YYYY-MM-DD[ HH:MM[:SS]], a DateTime, or the plugin's
# internal DD/MM/YYYY (_format_date output). Empty list if it cannot be parsed.
sub _ci_parse_ymd {
    my ($raw) = @_;
    return () unless defined $raw && $raw ne '';
    if ( blessed($raw) && $raw->can('ymd') ) {
        return ( $raw->year, $raw->month, $raw->day );
    }
    my ( $y, $m, $d );
    if ( $raw =~ /^\s*(\d{4})-(\d{1,2})-(\d{1,2})(?:[ T]|$)/ ) {
        ( $y, $m, $d ) = ( $1, $2, $3 );
    } elsif ( $raw =~ m{^\s*(\d{1,2})/(\d{1,2})/(\d{4})\s*$} ) {
        ( $d, $m, $y ) = ( $1, $2, $3 );
    } else {
        return ();
    }
    return () unless _ci_valid_ymd( $y, $m, $d );
    return ( $y + 0, $m + 0, $d + 0 );
}

sub _ci_format_ymd {
    my ( $fmt, $y, $m, $d ) = @_;
    return sprintf( '%04d-%02d-%02d', $y, $m, $d ) if $fmt eq 'iso';
    return sprintf( '%02d/%02d/%04d', $d, $m, $y ) if $fmt eq 'metric';
    return sprintf( '%02d.%02d.%04d', $d, $m, $y ) if $fmt eq 'dmydot';
    return sprintf( '%02d/%02d/%04d', $m, $d, $y );
}

# Display date in the library's Koha dateformat (same output as $KohaDates).
sub _ci_display_date {
    my ( $self, $raw ) = @_;
    my @ymd = _ci_parse_ymd($raw);
    return defined $raw ? "$raw" : '' unless @ymd;
    return _ci_format_ymd( $self->_ci_dateformat, @ymd );
}

# Spoken date with the month name. US libraries: "October 7"; others: "7 October".
# Spanish "7 de octubre", French "7 octobre" ("1er" for the first). The year is
# added only when it differs from the current year.
sub _ci_spoken_date {
    my ( $self, $y, $m, $d, $lang, $this_year ) = @_;
    $lang = _ci_normalize_language($lang);
    $lang = 'eng' unless $lang eq 'spa' || $lang eq 'fre';
    $this_year //= ( localtime() )[5] + 1900;
    my $month     = $CI_MONTHS[$m]{$lang};
    my $with_year = $y != $this_year;
    if ( $lang eq 'spa' ) {
        return "$d de $month" . ( $with_year ? " de $y" : '' );
    }
    if ( $lang eq 'fre' ) {
        return ( $d == 1 ? '1er' : $d ) . " $month" . ( $with_year ? " $y" : '' );
    }
    if ( $self->_ci_dateformat eq 'us' ) {
        return "$month $d" . ( $with_year ? ", $y" : '' );
    }
    return "$d $month" . ( $with_year ? " $y" : '' );
}

# Replace dates in a voice script with spoken dates. Dates are read in the library's
# dateformat (so 10/07/2026 is 7 October for us and 10 July for metric); ISO dates
# are always recognised. Anything that is not a valid date is left untouched.
sub _ci_speak_dates_in_text {
    my ( $self, $text, $lang, $this_year ) = @_;
    return '' unless defined $text && $text ne '';
    my $fmt   = $self->_ci_dateformat;
    my $speak = sub {
        my ( $y, $m, $d, $orig ) = @_;
        ( $y, $m, $d ) = ( $y + 0, $m + 0, $d + 0 );
        return _ci_valid_ymd( $y, $m, $d ) ? $self->_ci_spoken_date( $y, $m, $d, $lang, $this_year ) : $orig;
    };
    $text =~ s{\b(\d{4})-(\d{2})-(\d{2})(?:[ T]\d{2}:\d{2}(?::\d{2})?)?\b}{ $speak->( $1, $2, $3, $& ) }ge;
    if ( $fmt eq 'dmydot' ) {
        $text =~ s{\b(\d{1,2})\.(\d{1,2})\.(\d{4})\b}{ $speak->( $3, $2, $1, $& ) }ge;
    } elsif ( $fmt eq 'us' ) {
        $text =~ s{\b(\d{1,2})/(\d{1,2})/(\d{4})\b}{ $speak->( $3, $1, $2, $& ) }ge;
    } else {
        $text =~ s{\b(\d{1,2})/(\d{1,2})/(\d{4})\b}{ $speak->( $3, $2, $1, $& ) }ge;
    }
    return $text;
}

# Get notice template from Koha database for a specific letter code and transport
sub _get_notice_template {
    my ($self, $letter_code, $transport) = @_;
    
    return undef unless $letter_code && $transport;
    
    # Map transport to Koha's message_transport_type
    my %transport_map = (
        'sms' => 'sms',
        'phone' => 'phone',
        'call' => 'phone',
        'email' => 'email',
    );
    my $koha_transport = $transport_map{lc($transport)} || $transport;
    
    # Query Koha's letter table for the template
    my $dbh = C4::Context->dbh;
    my $sth = $dbh->prepare("
        SELECT content 
        FROM letter 
        WHERE module = 'circulation' 
        AND code = ? 
        AND message_transport_type = ?
        LIMIT 1
    ");
    $sth->execute($letter_code, $koha_transport);
    my ($template) = $sth->fetchrow_array();
    
    return $template;
}

# Render a notice template using Template Toolkit with provided data
sub _render_notice_template {
    my ($self, $template, $data) = @_;
    
    return '' unless $template;
    
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Use Template Toolkit to render with Koha-compatible settings
    my $tt = Template->new({
        ENCODING => 'utf8',
        INTERPOLATE => 0,
        POST_CHOMP => 1,
        # Add Koha date filter support
        FILTERS => {
            'KohaDates' => sub {
                my $date = shift;
                return $self->_ci_display_date($date);
            },
        },
    });
    
    my $output = '';
    $tt->process(\$template, $data, \$output) or do {
        my $error = $tt->error();
        $log->warn("Failed to render template: $error");
        $log->info("Template was: " . substr($template, 0, 200));
        $log->info("Data keys: " . join(', ', keys %$data));
        return '';
    };
    
    return $output;
}

sub _load_notification_mapping {
    my $self = shift;
    
    # Cache the mapping to avoid reloading on every call
    return $self->{_notification_mapping} if $self->{_notification_mapping};
    
    my $mapping_file = $self->bundle_path() . '/notification_mapping.yml';
    
    # Check if mapping file exists
    unless (-f $mapping_file) {
        warn "CirriusImpact: notification_mapping.yml not found at $mapping_file, using defaults\n";
        return $self->{_notification_mapping} = _get_default_notification_mapping();
    }
    
    # Load YAML file
    eval {
        my $yaml_content = do {
            local $/;
            open my $fh, '<', $mapping_file or die "Cannot open $mapping_file: $!";
            <$fh>;
        };
        
        $self->{_notification_mapping} = Load($yaml_content);
    };
    
    if ($@) {
        warn "CirriusImpact: Error loading notification_mapping.yml: $@, using defaults\n";
        return $self->{_notification_mapping} = _get_default_notification_mapping();
    }
    
    return $self->{_notification_mapping};
}

sub _get_default_notification_mapping {
    # Fallback default mapping if YAML file is not available
    return {
        # Overdue Notices - Type 1
        'ODUE'  => { type => 1, level => 1 },
        'ODUE2' => { type => 1, level => 2 },
        'ODUE3' => { type => 1, level => 3 },
        'DUE'      => { type => 1, level => 4 },
        'DUEDGST'  => { type => 1, level => 4 },
        
        # Hold Notices - Type 2
        'HOLD'              => { type => 2, level => 1 },
        'HOLDDGST'          => { type => 2, level => 1 },
        'HOLD_CHANGED'      => { type => 2, level => 2 },
        'HOLD_REMINDER'     => { type => 2, level => 3 },
        'HOLDPLACED'        => { type => 2, level => 4 },
        'HOLDPLACED_PATRON' => { type => 2, level => 5 },
        'HOLD_SLIP'         => { type => 2, level => 6 },
        
        # Circulation Notices - Type 3
        'CHECKOUT' => { type => 3, level => 1 },
        'CHECKIN'  => { type => 3, level => 2 },
        
        # Pre-due Notices - Type 4
        'PREDUE'      => { type => 4, level => 1 },
        'PREDUEDGST'  => { type => 4, level => 1 },
        
        # Renewal Notices - Type 5
        'RENEWAL'           => { type => 5, level => 1 },
        'AUTO_RENEWALS'     => { type => 5, level => 2 },
        'AUTO_RENEWALS_DGST' => { type => 5, level => 2 },
        
        # Membership Notices - Type 6
        'MEMBERSHIP_EXPIRY'  => { type => 6, level => 1 },
        'MEMBERSHIP_RENEWED' => { type => 6, level => 2 },
        'WELCOME'            => { type => 6, level => 3 },
    };
}

sub _get_patron_title {
    my ($pat) = @_;
    return '' unless $pat && ref($pat) eq 'HASH';
    
    # First try to get the patron's title field
    my $title = $pat->{title} || '';
    if ($title && $title ne '') {
        return $title;
    }
    
    # If title is empty, generate based on sex field
    my $sex = $pat->{sex} || '';
    if ($sex eq 'M') {
        return 'Mr.';
    } elsif ($sex eq 'F') {
        return 'Ms.';
    }
    
    # Return empty for unknown/other
    return '';
}

sub _add_hold {
    my ($self, $data, $hold) = @_;
    return unless $hold;
    my $biblio = $hold->biblio;
    my $branch_obj = eval { $hold->branch };
    my $pickup_lib;
    if ($branch_obj) {
        my $raw = $branch_obj->unblessed;
        $pickup_lib = { %$raw, name => $raw->{branchname}, code => $raw->{branchcode}, phone => $raw->{branchphone} };
    }
    my $sub = { hold => $hold->unblessed };
    $sub->{pickup_library} = $pickup_lib if $pickup_lib;
    if ($biblio) {
        $sub->{biblio} = $self->scrub_biblio($biblio->unblessed);
        $sub->{title}  = $biblio->title if $biblio->can('title');
    }
    $data->{holds} //= [];
    push @{ $data->{holds} }, $sub;
    $data->{items} //= [];
    push @{ $data->{items} }, { title => $sub->{title} } if $sub->{title};
}

# --- Multi-item notices (v1.3.5) --------------------------------------------
#
# Koha builds CHECKOUT, CHECKIN, RENEWAL and HOLDDGST incrementally: the letter is
# split on "----" into header/body/footer and one body is appended per event, so
# templates declare an empty list key in the header and emit "  - <id>" per event.
# PREDUEDGST, DUEDGST, AUTO_RENEWALS_DGST and ODUE* are rendered all at once and
# emit a comma-separated id list from a FOREACH loop. Both shapes are resolved here
# into one item list; templates reference it as {{ ci.titles }}, {{ ci.due }}, ...

# Ids from a YAML list, a comma/space separated string, or a single scalar.
sub _ci_id_list {
    my ($value) = @_;
    return () unless defined $value;
    my @raw = ref($value) eq 'ARRAY' ? @$value : split /[,\s]+/, "$value";
    return grep { /^\d+$/ } map { my $v = defined $_ ? "$_" : ''; $v =~ s/^\s+|\s+$//g; $v } @raw;
}

sub _ci_clean_title {
    my ($title) = @_;
    $title = '' unless defined $title;
    $title =~ s/[\s\/:;,.]+$//;
    $title =~ s/^\s+//;
    return $title;
}

sub _ci_checkout_item {
    my ($checkout) = @_;
    return undef unless $checkout;
    my $item   = eval { $checkout->item };
    my $biblio = $item ? eval { $item->biblio } : undef;
    return {
        id           => $checkout->issue_id,
        itemnumber   => $checkout->itemnumber // '',
        biblionumber => $biblio ? $biblio->biblionumber : ( $item ? $item->biblionumber : '' ),
        title        => _ci_clean_title( $biblio ? $biblio->title : '' ),
        date         => $checkout->date_due // '',
    };
}

sub _ci_hold_item {
    my ($hold) = @_;
    return undef unless $hold;
    my $biblio = eval { $hold->biblio };
    return {
        id           => $hold->reserve_id,
        itemnumber   => $hold->itemnumber // '',
        biblionumber => $hold->biblionumber // '',
        title        => _ci_clean_title( $biblio ? $biblio->title : '' ),
        date         => $hold->expirationdate // '',
    };
}

# Resolve checkouts / old_checkouts / holds id lists from a CirriusImpact YAML doc.
sub _ci_resolve_item_list {
    my ( $self, $yaml ) = @_;
    return [] unless ref($yaml) eq 'HASH';
    my @items;
    my %seen;
    for my $id ( _ci_id_list( $yaml->{checkouts} ) ) {
        next if $seen{"c$id"}++;
        my $co = Koha::Checkouts->find($id) || eval { Koha::Old::Checkouts->find($id) };
        my $it = _ci_checkout_item($co);
        push @items, $it if $it;
    }
    for my $id ( _ci_id_list( $yaml->{old_checkouts} ) ) {
        next if $seen{"c$id"}++;
        my $co = eval { Koha::Old::Checkouts->find($id) } || Koha::Checkouts->find($id);
        my $it = _ci_checkout_item($co);
        push @items, $it if $it;
    }
    if ( ref( $yaml->{holds} ) eq 'ARRAY' ) {
        for my $id ( _ci_id_list( $yaml->{holds} ) ) {
            next if $seen{"h$id"}++;
            my $hold = Koha::Holds->find($id) || eval { Koha::Old::Holds->find($id) };
            my $it = _ci_hold_item($hold);
            push @items, $it if $it;
        }
    }
    return \@items;
}

sub _ci_item_summary {
    my ( $self, $items ) = @_;
    my @titles = grep { length } map { $_->{title} } @$items;
    my ( %seen_date, @dates );
    for my $it (@$items) {
        next unless $it->{date};
        my $shown = $self->_ci_display_date( $it->{date} );
        push @dates, $shown if length $shown && !$seen_date{$shown}++;
    }
    my @shown = @titles > 2 ? @titles[ 0, 1 ] : @titles;
    my $extra = @titles - @shown;
    return {
        count            => scalar(@$items),
        titles           => join( '; ', @titles ),
        titles_comma     => join( ', ', @titles ),
        titles_2         => join( '; ', @shown ),
        titles_2_comma   => join( ', ', @shown ),
        more_en          => $extra ? " and $extra more" : '',
        more_es          => $extra ? " y $extra mas"    : '',
        more_fr          => $extra ? " et $extra de plus" : '',
        due              => join( ', ', @dates ),
        items            => $items,
    };
}

# Patron-facing title list: two titles, then a count of the rest.
sub _ci_notice_titles {
    my ( $titles, $sep ) = @_;
    my @t = grep { defined && length } @{ $titles || [] };
    return '' unless @t;
    my @shown = @t > 2 ? @t[ 0, 1 ] : @t;
    my $text = join( $sep, @shown );
    my $extra = @t - @shown;
    $text .= " and $extra more" if $extra;
    return $text;
}

# Copy the resolved item list onto every transport section (before legacy backfills).
sub _ci_apply_item_list_to_sections {
    my ( $self, $data ) = @_;
    my $ci = $data->{ci};
    return unless ref($ci) eq 'HASH' && $ci->{count};
    my @items = @{ $ci->{items} };
    for my $chan (qw(sms call email whatsapp)) {
        my $section = $data->{$chan};
        next unless ref($section) eq 'HASH';
        $section->{itemsID}      ||= join( '; ', grep { length } map { $_->{itemnumber} } @items );
        $section->{biblionumber} ||= $items[0]->{biblionumber};
        $section->{title}        ||= $ci->{titles};
        $section->{date}         ||= $items[0]->{date};
        $section->{itemsID_list} ||= [ map { $_->{itemnumber} } @items ];
        $section->{title_list}   ||= [ map { $_->{title} } @items ];
        $section->{date_list}    ||= [ map { $_->{date} } @items ];
    }
    return;
}

# --- Plugin REST API -------------------------------------------------------
#
# Exposes endpoints used by the remote CirriusImpact service to update the
# Koha-side status of a notice after it has been transmitted out via the
# nightly SFTP push.
#
# Mounted at /api/v1/contrib/cirriusimpact/...
#
#   POST /message/{message_id}/status   - set status to sent | inprogress | failed
#   POST /message/{message_id}/content  - update message subject / content
#
# OpenAPI spec lives next to this file at
#   Koha/Plugin/Com/CirriusImpact/openapi.json
# Implementation lives at
#   Koha/Plugin/Com/CirriusImpact/API.pm
# ---------------------------------------------------------------------------

sub api_routes {
    my ($self, $args) = @_;

    my $spec_str = $self->mbf_read('openapi.json');
    return {} unless $spec_str;

    my $spec;
    eval { $spec = decode_json($spec_str); };
    if ($@ || !$spec) {
        warn "CirriusImpact: failed to load openapi.json: $@\n";
        return {};
    }
    return $spec;
}

sub api_namespace {
    return 'cirriusimpact';
}


# Post-fill SMS fields if TT didn't resolve them in notice config
sub _ci_postfill_sms {

    my ($self, $data, $args) = @_;
    return unless ref($data) eq 'HASH';
    $data->{sms} //= {};

    my $patron = $data->{patron} // {};
    my $lib    = $data->{library} // {};
    my $biblio = $data->{biblio}  // {};
    my $items  = $data->{items};
    my $holdsA = $data->{holds};

    my $hold   = (ref($holdsA) eq 'ARRAY' && @$holdsA) ? $holdsA->[0] : {};
    my $hraw   = $hold->{raw} // {};

    my $get = sub { my ($h, $k, $fb) = @_; return defined $h->{$k} && $h->{$k} ne '' ? $h->{$k} : ($fb // ''); };
    my $fill = sub { my ($hash, $key, $val) = @_; $hash->{$key} = (defined $hash->{$key} && $hash->{$key} ne '') ? $hash->{$key} : (defined $val ? $val : ''); };

    my $title = $get->($hold,'title',$get->($biblio,'title',''));
    if (!$title && ref($items) eq 'ARRAY' && @$items) { $title = $items->[0]{title} // ''; }

    my $branch_code  = $get->($lib, 'code', $get->($lib,'branchcode',''));
    my $branch_name  = $get->($lib, 'name', $get->($lib,'branchname',''));
    my $branch_phone = $get->($lib, 'phone', $get->($lib,'branchphone',''));

    my $msgid        = $get->($hraw, 'reserve_id', $data->{message}{message_id});
    my $itemsID      = $get->($hraw, 'biblionumber', $get->($biblio, 'biblionumber',''));

    my $lang         = _ci_normalize_language($get->($patron, 'lang', ''));
    my $transport    = $data->{message}{transport} // $data->{message_type}{transport} // 'sms';

    my $s = ($data->{sms} //= {});
    $fill->($s, 'to',                    $get->($patron, 'smsalertnumber', ''));
    $fill->($s, 'reference',             $data->{message}{message_id});
    $fill->($s, 'text',                  '');
    $fill->($s, 'msgid',                 $msgid);
    $fill->($s, 'commType',              ($s->{commType} && $s->{commType} =~ /\S/ ? $s->{commType} : 'sms'));
    $fill->($s, 'language',              $lang);
    # Use letter code from meta instead of transport type
    my $letter_code = $data->{message}{letter_code} || ($s->{meta} && $s->{meta}->{letter_code}) || '';
    $fill->($s, 'notificationType',      $letter_code);
    _ci_filter_channels_by_transport($data, $transport);
    $fill->($s, 'notificationLevel',     '');
    $fill->($s, 'patronBarCode',         $get->($patron,'cardnumber',''));
    # Populate STAB_userSaluation based on patron's sex field if title is empty
    my $patron_title = $get->($patron,'title','');
    if (!$patron_title || $patron_title eq '') {
        my $sex = $get->($patron,'sex','');
        if ($sex eq 'M') {
            $patron_title = 'Mr.';
        } elsif ($sex eq 'F') {
            $patron_title = 'Ms.';
        } else {
            $patron_title = '';  # Keep empty for unknown/other
        }
    }
    $fill->($s, 'STAB_userSaluation', $patron_title);
    $fill->($s, 'patronFirstName',       $get->($patron,'firstname',''));
    $fill->($s, 'patronLastName',        $get->($patron,'surname',''));
    $fill->($s, 'phone',                 $get->($patron,'smsalertnumber',''));
    $fill->($s, 'email',                 $get->($patron,'email',''));
    $fill->($s, 'branch',                $branch_code);
    $fill->($s, 'branchname',            $branch_name);
    $fill->($s, 'itemsID',               $itemsID);
    $fill->($s, 'date',                  $get->($hraw,'waitingdate',$get->($hraw,'notificationdate','')));
    $fill->($s, 'title',                 $title);
    $fill->($s, 'DeliveryOptionID',      '');
    $fill->($s, 'LanguageID',            '');
    $fill->($s, 'NotificationTypeID',    '');
    $fill->($s, 'ReportingOrgID',        '');
    $fill->($s, 'PatronID',              $get->($patron,'borrowernumber',''));
    $fill->($s, 'ItemRecordID',          '');
    $fill->($s, 'RequestID',             $msgid);
    $fill->($s, 'PickupAreaDescription', ($get->($lib,'pickup_location','') || $get->($hraw,'branchcode','')));
    $fill->($s, 'TxnID',                 $get->($s, 'TxnID', $data->{message}{message_id}));
    $fill->($s, 'AccountBalance',        '');

    if ( !defined $s->{title} || $s->{title} eq '' ) {
        my $derived = _ci_extract_title_from_text( $s->{text}, $s->{branchname} );
    _ci_fill_titles($data); # Ensure titles filled from Koha where possible
        $s->{title} = $derived if defined $derived && $derived ne '';
    }

    if (defined $s->{text} && $s->{text} =~ /Call\s*\.\s*$/ && $branch_phone ne '') {
        $s->{text} =~ s/Call\s*\.\s*$/Call $branch_phone./;
    }
    if ((!defined $s->{branchname} || $s->{branchname} eq '') && defined $s->{text} && $s->{text} =~ /\[([^\]]+)\]/) {
        $s->{branchname} = $1 if $1;
    }
    if (!defined $s->{branch} || $s->{branch} eq '') {
        $s->{branch} = $get->($patron,'branchcode','');
    }
    return $data;

}

sub _ci_extract_title_from_text {

    my ($text, $branchname) = @_;
    return '' unless defined $text && $text ne '';

    if ( $text =~ /ready\s*:\s*(.+?)\s+at\s+\S/iu ) {
        my $t = $1; $t =~ s/\s+[.?!]\s*$//; return $t;
    }
    if ( $text =~ /ready\s+at\s+.+?\s*:\s*(.+?)(?:\s+Questions\b|[.?!]\s*|$)/iu ) {
        my $t = $1; $t =~ s/\s+[.?!]\s*$//; return $t;
    }
    if ( $text =~ /ready\s+for\s+pickup\s*:\s*(.+?)(?:[.?!]\s*|$)/iu ) {
        my $t = $1; $t =~ s/\s+[.?!]\s*$//; return $t;
    }
    return '';

}

# Extracts a title from biblio.title if present; otherwise falls back to the
# outgoing rendered strings (sms.text or call.script).
sub _ci_extract_title {
    my ($self, $payload) = @_;

    # 1) Prefer the direct biblio title if present
    my $title = '';
    if (exists $payload->{biblio}
        && defined $payload->{biblio}->{title}
        && $payload->{biblio}->{title} ne '') {
        $title = $payload->{biblio}->{title};
    }

    # 2) If still blank, parse from SMS text or Phone script
    if (!$title) {
        my $text = '';
        if (exists $payload->{sms}
            && defined $payload->{sms}->{text}
            && $payload->{sms}->{text} ne '') {
            $text = $payload->{sms}->{text};
        }
        if (!$text && exists $payload->{call}
            && defined $payload->{call}->{script}
            && $payload->{call}->{script} ne '') {
            $text = $payload->{call}->{script};
        }

        if ($text) {
            # Pattern A: "... ready: TITLE at BRANCH ..."
            if ($text =~ /ready\s*:\s*(.+?)\s+at\s+\S/iu) {
                my $t = $1; $t =~ s/\s+[.?!]\s*$//; $title = $t;
            }
            # Pattern B: "... ready at BRANCH : TITLE  Questions?/."
            elsif ($text =~ /ready\s+at\s+.+?\s*:\s*(.+?)(?:\s+Questions\b|[.?!]\s*|$)/iu) {
                my $t = $1; $t =~ s/\s+[.?!]\s*$//; $title = $t;
            }
            # Pattern C: "... ready for pickup: TITLE . Please ..."
            elsif ($text =~ /ready\s+for\s+pickup\s*:\s*(.+?)(?:[.?!]\s*|$)/iu) {
                my $t = $1; $t =~ s/\s+[.?!]\s*$//; $title = $t;
            }
            else {
                # Fallback: take text after first colon, then clean common tails
                if ($text =~ /:\s*(.+)$/u) {
                    my $t = $1;
                    $t =~ s/\s+at\s+[^.?!]+$//;     # drop trailing " at Branch"
                    $t =~ s/\s+Questions\?.*$//i;   # drop trailing Questions?
                    $t =~ s/\s*[\.\?!]\s*$//;       # drop trailing punctuation
                    $title = $t;
                }
            }
        }
    }

    # 3) Normalize/trim
    $title //= '';
    $title =~ s/^\s+|\s+$//g;
    return $title;
}

sub _ci_postfill_all {

    my ($self, $data) = @_;
    return unless ref($data) eq 'HASH';

    $self->_ci_postfill_sms($data);

    my $patron = $data->{patron} // {};
    my $lib    = $data->{library} // {};
    my $biblio = $data->{biblio}  // {};
    my $holdsA = $data->{holds};
    my $hold   = (ref($holdsA) eq 'ARRAY' && @$holdsA) ? $holdsA->[0] : {};
    my $hraw   = $hold->{raw} // {};

    my $get = sub { my ($h, $k, $fb) = @_; return defined $h->{$k} && $h->{$k} ne '' ? $h->{$k} : ($fb // ''); };

    my $title = $get->($hold,'title',$get->($biblio,'title',''));
    $title ||= $data->{sms}{title};
    if ( !$title || $title eq '' ) {
        my $maybe = _ci_extract_title_from_text( $data->{sms}{text}, $data->{sms}{branchname} );
        $title = $maybe if defined $maybe && $maybe ne '';
    _ci_fill_titles($data);
    }

    my $branch_code  = $get->($lib,'code',$get->($lib,'branchcode',''));
    my $branch_name  = $get->($lib,'name',$get->($lib,'branchname',''));
    my $branch_phone = $get->($lib,'phone',$get->($lib,'branchphone',''));
    my $msgid        = $get->($hraw,'reserve_id',$data->{message}{message_id});

    if ( ( !defined $data->{call}{title} || $data->{call}{title} eq '' )
     && length( $data->{call}{script} // '' ) ) {

    my $ct = $self->_ci_extract_title({
        call   => { script => $data->{call}{script} },
        sms    => { text   => $data->{sms}{text} // '' },
        biblio => { title  => $data->{biblio}{title} // '' },
    });

    $data->{call}{title} = $ct if defined $ct && $ct ne '';
}
    $data->{whatsapp} //= {};
    for my $k (qw(to reference text msgid commType language notificationType notificationLevel patronBarCode STAB_userSaluation patronFirstName patronLastName phone email branch branchname itemsID date title DeliveryOptionID LanguageID NotificationTypeID ReportingOrgID PatronID ItemRecordID RequestID PickupAreaDescription TxnID AccountBalance)) {
        $data->{whatsapp}{$k} = $data->{whatsapp}{$k} // $data->{sms}{$k} // '';
    }
    $data->{whatsapp}{commType} = ($data->{whatsapp}{commType} && $data->{whatsapp}{commType} =~ /\S/) ? $data->{whatsapp}{commType} : 'whatsapp';

    $data->{email} //= {};
    my $e = $data->{email};
    $e->{to}          = $e->{to}          // $get->($patron,'email','');
    $e->{subject}     = $e->{subject}     // ($data->{message}{subject} // '');
    $e->{title}       = $e->{title}       || $title || '';
    $e->{branch}      = $e->{branch}      // $branch_code;
    $e->{branchname}  = $e->{branchname}  // $branch_name;
    $e->{branchphone} = $e->{branchphone} // $branch_phone;
    $e->{PatronID}    = $e->{PatronID}    // $get->($patron,'borrowernumber','');
    $e->{RequestID}   = $e->{RequestID}   // $msgid;

    $data->{call} //= {};
    my $c = $data->{call};
    $c->{to}          = $c->{to}          // $get->($patron,'phone',$get->($patron,'smsalertnumber',''));
    $c->{phone}       = $c->{phone}       // $c->{to} // $get->($patron,'phone',$get->($patron,'smsalertnumber',''));
    $c->{branch}      = $c->{branch}      // $branch_code;
    $c->{branchname}  = $c->{branchname}  // $branch_name;
    $c->{branchphone} = $c->{branchphone} // $branch_phone;
    $c->{title}       = $c->{title}       || $title || '';
    $c->{RequestID}   = $c->{RequestID}   // $msgid;

    return $data;

}

# --- CirriusImpact: keep only one channel matching Koha transport ---
sub _ci_filter_channels_by_transport {
    my ($data, $transport) = @_;
    return unless $data && ref($data) eq 'HASH';
    return unless $transport;

    my %map = (
        phone    => 'call',
        sms      => 'sms',
        email    => 'email',
        whatsapp => 'whatsapp',
    );
    my $keep = $map{lc $transport} // '';
    return unless $keep;

    for my $k (qw/call sms email whatsapp/) {
        next if $k eq $keep;
        delete $data->{$k} if exists $data->{$k};
    }
}
# --- end ---



sub _ci_overdue_title_for_patron {
    my ($borrowernumber) = @_;
    return '' unless $borrowernumber;

    my $schema = Koha::Database->new->schema;
    my $dbh = $schema->storage->dbh;
    my $sql = q{
        SELECT b.title
        FROM issues i
        JOIN items it ON it.itemnumber = i.itemnumber
        JOIN biblio b ON b.biblionumber = it.biblionumber
        WHERE i.borrowernumber = ?
          AND i.returndate IS NULL
          AND i.date_due < NOW()
        ORDER BY i.date_due ASC
        LIMIT 1
    };
    my $sth = $dbh->prepare($sql);
    $sth->execute($borrowernumber);
    my ($title) = $sth->fetchrow_array;
    $sth->finish;
    return $title // '';
}




sub _ci_should_suppress_phone_for_odue {
    my ($self, $borrowernumber) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    my $cfg = eval { $self->retrieve_data } || {};
    my $on  = 1;
    if ($cfg && ref($cfg) eq 'HASH') {
        my $flag = $cfg->{skip_odue_if_other_if_sms_or_email};
        $on = $flag if defined $flag; # default ON if missing
    }
    
    $log->info("Suppression config check: on=$on, borrowernumber=" . ($borrowernumber || 'undef'));
    
    return 0 unless $on;
    return 0 unless $borrowernumber;

    my $pat = Koha::Patrons->find($borrowernumber);
    return 0 unless $pat;
    
    $log->info("Patron found: " . $pat->firstname . " " . $pat->surname);

    # Check messaging preferences using database directly for reliability
    my $dbh = C4::Context->dbh;
    my $sql = q{
        SELECT ma.message_name, bmp.wants_digest, bmt.message_transport_type
        FROM borrower_message_preferences bmp
        JOIN message_attributes ma ON bmp.message_attribute_id = ma.message_attribute_id
        LEFT JOIN borrower_message_transport_preferences bmt ON bmp.borrower_message_preference_id = bmt.borrower_message_preference_id
        WHERE bmp.borrowernumber = ?
    };
    
    my $sth = $dbh->prepare($sql);
    $sth->execute($borrowernumber);
    
    my $has_sms = 0;
    my $has_email = 0;
    
    while (my ($message_name, $wants_digest, $transport) = $sth->fetchrow_array) {
        $log->info("DB Pref: letter_code=$message_name, wants_digest=$wants_digest, transport=$transport");
        
        # Check for all ODUE variants (ODUE, ODUE2, ODUE3, etc.)
        if (($message_name || '') =~ /^ODUE/ && ($wants_digest || 0) == 0) {
            $has_sms   ||= (($transport || '') eq 'sms');
            $has_email ||= (($transport || '') eq 'email');
        }
    }
    $sth->finish;
    
    $log->info("Final suppression decision: has_sms=$has_sms, has_email=$has_email");
    return ($has_sms || $has_email) ? 1 : 0;
}
# --- helper: backfill CHECKOUT identifiers ---
sub _ci_backfill_checkout_identifiers {
    my ($self, $data) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Determine which sections actually exist (not just what transport says)
    # Check all possible transport sections
    my @sections_to_check = ();
    push @sections_to_check, ['call', $data->{call}] if $data->{call} && ref($data->{call}) eq 'HASH';
    push @sections_to_check, ['sms', $data->{sms}] if $data->{sms} && ref($data->{sms}) eq 'HASH';
    push @sections_to_check, ['email', $data->{email}] if $data->{email} && ref($data->{email}) eq 'HASH';
    push @sections_to_check, ['whatsapp', $data->{whatsapp}] if $data->{whatsapp} && ref($data->{whatsapp}) eq 'HASH';
    
    # Process each section that exists
    for my $section_info (@sections_to_check) {
        my ($section_name, $section) = @$section_info;
        
        # Get letter code from the section
        my $letter = $section->{meta} && $section->{meta}->{letter_code} ? $section->{meta}->{letter_code} : ($data->{meta} && $data->{meta}->{letter_code} || '');
        
        $log->info("_ci_backfill_checkout_identifiers: section=$section_name, letter=$letter");
        
        # Only work with CHECKOUT notices (including CHECKOUT-CI)
        next unless (_ci_base_letter_code($letter||'') eq 'CHECKOUT');

    my $has_all = sub {
        my $result = ($section->{itemsID} && $section->{biblionumber} && $section->{title});
        $log->info("has_all check: itemsID=" . ($section->{itemsID}||'') . ", biblionumber=" . ($section->{biblionumber}||'') . ", title=" . ($section->{title}||'') . " -> result=" . ($result ? '1' : '0'));
        return $result;
    };

    # If we already have all data, nothing to do
    return if $has_all->();

    # Get patron ID
    my $pid = $data->{PatronID}
        || ($data->{patron} && $data->{patron}->{borrowernumber})
        || ($data->{call} && $data->{call}->{PatronID})
        || ($section->{PatronID});

    $log->info("Attempting to query Checkouts for patron: " . ($pid || 'NO PID'));

    if ($pid) {
        $log->info("Querying Checkouts for borrowernumber=$pid");
        
        # Use direct SQL query to get checkout info
        my $dbh = C4::Context->dbh;
        my $sql = q{
            SELECT i.itemnumber, it.biblionumber, b.title, i.date_due, i.issue_id
            FROM issues i
            JOIN items it ON it.itemnumber = i.itemnumber
            JOIN biblio b ON b.biblionumber = it.biblionumber
            WHERE i.borrowernumber = ?
              AND i.returndate IS NULL
            ORDER BY i.issuedate DESC
        };
        my $sth = $dbh->prepare($sql);
        $sth->execute($pid);
        
        my @checkouts;
        while (my ($itemnumber, $biblionumber, $title, $date_due, $issue_id) = $sth->fetchrow_array) {
            push @checkouts, {
                itemnumber => $itemnumber,
                biblionumber => $biblionumber,
                title => $title,
                date_due => $date_due,
                issue_id => $issue_id
            };
        }
        $sth->finish;
        
        $log->info("Found " . scalar(@checkouts) . " checkouts for patron $pid");
        
        if (@checkouts) {
            # Try to match title from the script/text if available
            my $title_from_message = '';
            if ($section->{script}) {
                # Extract title from: "You checked out [TITLE] due..."
                if ($section->{script} =~ /You checked out\s+(.+?)\s+due/i) {
                    $title_from_message = $1;
                    $title_from_message =~ s/\s+$//;  # trim trailing space
                    $log->info("Extracted title from script: '$title_from_message'");
                }
            } elsif ($section->{text}) {
                # Extract title from SMS text if present
                if ($section->{text} =~ /Checked out:\s+(.+?)\.\s+Due/i) {
                    $title_from_message = $1;
                    $title_from_message =~ s/\s+$//;
                    $log->info("Extracted title from text: '$title_from_message'");
                }
            }
            
            # Find matching checkout by title
            my $checkout_data;
            if ($title_from_message) {
                for my $c (@checkouts) {
                    my $db_title = $c->{title} || '';
                    $db_title =~ s/\s*[\/\:]?\s*$//;  # Trim trailing / : and spaces
                    if ($db_title eq $title_from_message || $db_title =~ /^\Q$title_from_message\E/) {
                        $checkout_data = $c;
                        $log->info("Matched title '$title_from_message' to checkout item " . $c->{itemnumber});
                        last;
                    }
                }
            }
            
            # Fallback: use yaml_doc_index if no match found
            unless ($checkout_data) {
                my $yaml_doc_index = $data->{message_type}->{yaml_doc_index} // 0;
                my $index = $yaml_doc_index % scalar(@checkouts);
                $checkout_data = $checkouts[$index];
                $log->info("No title match, using index $index (yaml_doc $yaml_doc_index)");
            }
            
            if ($checkout_data) {
                my $title = $checkout_data->{title} || '';

                $section->{itemsID}      ||= $checkout_data->{itemnumber} || '';
                $section->{biblionumber} ||= $checkout_data->{biblionumber} || '';
                $section->{title}        ||= $title;
                $section->{date}         ||= $checkout_data->{date_due} || '';
                
                my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                $log->info("Backfill CHECKOUT: Set title to '$title' for message $message_id section=$section_name");
            }
        }
    }
    } # end for each section

    return;
}

# --- helper: backfill CHECKIN identifiers ---
sub _ci_backfill_checkin_identifiers {
    my ($self, $data) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Determine which sections actually exist
    my @sections_to_check = ();
    push @sections_to_check, ['call', $data->{call}] if $data->{call} && ref($data->{call}) eq 'HASH';
    push @sections_to_check, ['sms', $data->{sms}] if $data->{sms} && ref($data->{sms}) eq 'HASH';
    push @sections_to_check, ['email', $data->{email}] if $data->{email} && ref($data->{email}) eq 'HASH';
    push @sections_to_check, ['whatsapp', $data->{whatsapp}] if $data->{whatsapp} && ref($data->{whatsapp}) eq 'HASH';
    
    # Process each section that exists
    for my $section_info (@sections_to_check) {
        my ($section_name, $section) = @$section_info;
        
        # Get letter code from the section
        my $letter = $section->{meta} && $section->{meta}->{letter_code} ? $section->{meta}->{letter_code} : ($data->{meta} && $data->{meta}->{letter_code} || '');
        
        $log->info("_ci_backfill_checkin_identifiers: section=$section_name, letter=$letter");
        
        # Only work with CHECKIN notices (including CHECKIN-CI)
        next unless (_ci_base_letter_code($letter||'') eq 'CHECKIN');

    my $has_all = sub {
        my $result = ($section->{itemsID} && $section->{biblionumber} && $section->{title});
        $log->info("has_all check: itemsID=" . ($section->{itemsID}||'') . ", biblionumber=" . ($section->{biblionumber}||'') . ", title=" . ($section->{title}||'') . " -> result=" . ($result ? '1' : '0'));
        return $result;
    };

    # If we already have all data, nothing to do
    return if $has_all->();

    # Get patron ID
    my $pid = $data->{PatronID}
        || ($data->{patron} && $data->{patron}->{borrowernumber})
        || ($data->{call} && $data->{call}->{PatronID})
        || ($section->{PatronID});

    $log->info("Attempting to query Check-ins (old_issues) for patron: " . ($pid || 'NO PID'));

    if ($pid) {
        $log->info("Querying old_issues for borrowernumber=$pid");
        
        # Use direct SQL query to get recent check-in info from old_issues
        my $dbh = C4::Context->dbh;
        my $sql = q{
            SELECT oi.itemnumber, it.biblionumber, b.title, oi.returndate
            FROM old_issues oi
            JOIN items it ON it.itemnumber = oi.itemnumber
            JOIN biblio b ON b.biblionumber = it.biblionumber
            WHERE oi.borrowernumber = ?
              AND oi.returndate IS NOT NULL
              AND oi.returndate >= DATE_SUB(NOW(), INTERVAL 1 DAY)
            ORDER BY oi.returndate DESC
        };
        my $sth = $dbh->prepare($sql);
        $sth->execute($pid);
        
        my @checkins;
        while (my ($itemnumber, $biblionumber, $title, $returndate) = $sth->fetchrow_array) {
            push @checkins, {
                itemnumber => $itemnumber,
                biblionumber => $biblionumber,
                title => $title,
                returndate => $returndate
            };
        }
        $sth->finish;
        
        $log->info("Found " . scalar(@checkins) . " recent check-ins for patron $pid");
        
        if (@checkins) {
            # Try to match title from the script/text if available
            my $title_from_message = '';
            if ($section->{script}) {
                # Extract title from: "...item was checked in: [TITLE]. Thank you!"
                if ($section->{script} =~ /checked in:\s+(.+?)\.\s+Thank you/i) {
                    $title_from_message = $1;
                    $title_from_message =~ s/^\s+|\s+$//g;  # trim whitespace
                    $log->info("Extracted title from script: '$title_from_message'");
                }
            } elsif ($section->{text}) {
                # Extract title from SMS text if present
                if ($section->{text} =~ /checked in:\s+(.+?)\.\s+Thank you/i) {
                    $title_from_message = $1;
                    $title_from_message =~ s/^\s+|\s+$//g;
                    $log->info("Extracted title from text: '$title_from_message'");
                }
            }
            
            # Find matching check-in by title
            my $checkin_data;
            if ($title_from_message) {
                for my $c (@checkins) {
                    my $db_title = $c->{title} || '';
                    $db_title =~ s/\s*[\/\:]?\s*$//;  # Trim trailing / : and spaces
                    if ($db_title eq $title_from_message || $db_title =~ /^\Q$title_from_message\E/) {
                        $checkin_data = $c;
                        $log->info("Matched title '$title_from_message' to check-in item " . $c->{itemnumber});
                        last;
                    }
                }
            }
            
            # Fallback: use yaml_doc_index if no match found
            unless ($checkin_data) {
                my $yaml_doc_index = $data->{message_type}->{yaml_doc_index} // 0;
                my $index = $yaml_doc_index % scalar(@checkins);
                $checkin_data = $checkins[$index];
                $log->info("No title match, using index $index (yaml_doc $yaml_doc_index)");
            }
            
            if ($checkin_data) {
                my $title = $checkin_data->{title} || '';

                $section->{itemsID}      ||= $checkin_data->{itemnumber} || '';
                $section->{biblionumber} ||= $checkin_data->{biblionumber} || '';
                $section->{title}        ||= $title;
                $section->{date}         ||= $checkin_data->{returndate} || '';
                
                my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                $log->info("Backfill CHECKIN: Set title to '$title' for message $message_id section=$section_name");
            }
        }
    }
    } # end for each section

    return;
}

# --- helper: ensure title appears in text/script ---

sub _ci_insert_title_into_text {
    my ($self_or_text, $title_or_text, $maybe_title) = @_;
    
    # Handle both method and function call styles
    my ($text, $title);
    if (ref($self_or_text)) {
        # Called as method: $self->_ci_insert_title_into_text($text, $title)
        $text = $title_or_text;
        $title = $maybe_title;
    } else {
        # Called as function: _ci_insert_title_into_text($text, $title)
        $text = $self_or_text;
        $title = $title_or_text;
    }
    
    return $text unless defined $text;
    return $text unless defined $title && $title ne '';
    return $text if index($text, $title) >= 0;   # don't double-insert

    # squeeze repeat spaces
    $text =~ s/\s{2,}/ /g;

    # Replace literal placeholder if present
    if ($text =~ /<<\s*biblio\.title\s*>>/) {
        $text =~ s/<<\s*biblio\.title\s*>>/$title/g;
        return $text;
    }

    # Insert right after 'overdue:' (handles 'overdue :' too)
    if ($text =~ /(overdue\s*:\s*)/i) {
        $text =~ s/(overdue\s*:\s*)/$1$title /i;
        return $text;
    }

    # Fallback: append
    $text .= " Title: $title";
    return $text;
}


1;
# --- CirriusImpact: direct title lookup helpers ---
sub _ci_get_title {
    my (%args) = @_;

    if ( my $itemnumber = $args{itemnumber} ) {
        my $item = Koha::Items->find($itemnumber);
        return $item ? ($item->biblio->title // '') : '';
    }
    if ( my $biblionumber = $args{biblionumber} ) {
        my $biblio = Koha::Biblios->find($biblionumber);
        return $biblio ? ($biblio->title // '') : '';
    }
    if ( my $issue_id = $args{issue_id} ) {
        my $issue = Koha::Checkouts->find($issue_id);
        return $issue ? ($issue->item->biblio->title // '') : '';
    }
    if ( my $reserve_id = $args{reserve_id} ) {
        my $hold = Koha::Holds->find($reserve_id);
        return $hold ? ($hold->biblio->title // '') : '';
    }
    return '';
}

sub _ci_guess_ids_from_channel {
    my ($ch) = @_;
    my %h;
    # Try common keys in various casings used by the plugin
    for my $k (qw/biblionumber biblioNumber biblio_id biblioId BiblioNumber/) {
        $h{biblionumber} ||= $ch->{$k} if defined $ch->{$k} && $ch->{$k} ne '';
    }
    for my $k (qw/itemnumber itemNumber itemsID ItemRecordID ItemNumber/) {
        $h{itemnumber} ||= $ch->{$k} if defined $ch->{$k} && $ch->{$k} ne '';
    }
    for my $k (qw/issue_id issueId issueID/){
        $h{issue_id} ||= $ch->{$k} if defined $ch->{$k} && $ch->{$k} ne '';
    }
    for my $k (qw/reserve_id request_id ReserveId RequestID/) {
        $h{reserve_id} ||= $ch->{$k} if defined $ch->{$k} && $ch->{$k} ne '';
    }
    return %h;
}

sub _ci_fill_titles {
    my ($data) = @_;
    return unless $data && ref($data) eq 'HASH';

    # Inherit IDs from top-level biblio if channels lack them
    my $b = $data->{biblio};
    if ($b && ref($b) eq 'HASH') {
        for my $k (qw/call sms email whatsapp/) {
            next unless exists $data->{$k} && ref($data->{$k}) eq 'HASH';
            $data->{$k}->{biblionumber} ||= $b->{biblionumber} if defined $b->{biblionumber};
        }
    }

    for my $k (qw/call sms email whatsapp/) {
        next unless exists $data->{$k} && ref($data->{$k}) eq 'HASH';
        my $ch = $data->{$k};
        next if defined $ch->{title} && $ch->{title} ne '';

        # Try direct Koha lookups first (preferred)
        my %ids = _ci_guess_ids_from_channel($ch);
        my $title = '';
        $title ||= _ci_get_title( itemnumber   => $ids{itemnumber} )   if $ids{itemnumber};
        $title ||= _ci_get_title( biblionumber => $ids{biblionumber} ) if $ids{biblionumber};
        $title ||= _ci_get_title( issue_id     => $ids{issue_id} )     if $ids{issue_id};
        $title ||= _ci_get_title( reserve_id   => $ids{reserve_id} )   if $ids{reserve_id};

        # If still blank, fall back to top-level biblio info
        if (!$title || $title eq '') {
            if ($b && ref($b) eq 'HASH' && defined $b->{title} && $b->{title} ne '') {
                $title = $b->{title};
            } elsif ($b && ref($b) eq 'HASH' && $b->{biblionumber}) {
                my $t = _ci_get_title( biblionumber => $b->{biblionumber} );
                $title = $t if defined $t && $t ne '';
            }
        }

# Patron-level overdue fallback (ODUE): if still empty and we have PatronID
if ((!defined $title || $title eq '') && ($data->{PatronID} || ($data->{sms} && $data->{sms}->{PatronID}) || ($data->{call} && $data->{call}->{PatronID}))) {
    my $pid = $data->{PatronID} || ($data->{sms} && $data->{sms}->{PatronID}) || ($data->{call} && $data->{call}->{PatronID});
    my $t2 = _ci_overdue_title_for_patron($pid);
    $title = $t2 if defined $t2 && $t2 ne '';
}
# Only set title if it's not already set (don't overwrite titles from _ci_backfill_odue_identifiers)
$ch->{title} = $title if (defined $title && $title ne '' && (!defined $ch->{title} || $ch->{title} eq ''));

    }
}


# --- end helpers ---
# Needs: use Koha::DateUtils qw(dt_from_string);
#        use Koha::Issues;

sub _ci_backfill_odue_identifiers {
    my ($self, $data) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Determine which sections actually exist (not just what transport says)
    my @sections_to_check = ();
    push @sections_to_check, ['call', $data->{call}] if $data->{call} && ref($data->{call}) eq 'HASH';
    push @sections_to_check, ['sms', $data->{sms}] if $data->{sms} && ref($data->{sms}) eq 'HASH';
    
    # Process each section that exists
    for my $section_info (@sections_to_check) {
        my ($section_name, $section) = @$section_info;
        
        # Get letter code from the section
        my $letter = $section->{meta} && $section->{meta}->{letter_code} ? $section->{meta}->{letter_code} : ($data->{meta} && $data->{meta}->{letter_code} || '');
        
        $log->info("_ci_backfill_odue_identifiers: section=$section_name, letter=$letter");
        
        # Work with all ODUE variants (ODUE, ODUE2, ODUE3, etc.)
        next unless (($letter||'') =~ /^ODUE/);

    my $has_all = sub {
        my $result = ($section->{itemsID} && $section->{biblionumber} && $section->{title});
        $log->info("has_all check: itemsID=" . ($section->{itemsID}||'') . ", biblionumber=" . ($section->{biblionumber}||'') . ", title=" . ($section->{title}||'') . " -> result=" . ($result ? '1' : '0'));
        return $result;
    };

    # 1) Try existing items array (if earlier code built one)
    if (!$has_all->() && ref($data->{items}) eq 'ARRAY' && @{$data->{items}}) {
        # pick the earliest due if present, else first
        my @items = @{$data->{items}};
        @items = sort {
            (($a->{date_due} // $a->{due_date} // '') cmp ($b->{date_due} // $b->{due_date} // ''))
        } @items if (defined $items[0]{date_due} || defined $items[0]{due_date});

        my $it0 = $items[0] || {};
        $section->{itemsID}      ||= $it0->{itemnumber} || '';
        $section->{biblionumber} ||= $it0->{biblionumber} || ($it0->{biblio} && $it0->{biblio}->{biblionumber}) || '';
        $section->{title}        ||= $it0->{title} || ($it0->{biblio} && $it0->{biblio}->{title}) || '';
        $section->{date}         ||= $it0->{date_due} || $it0->{due_date} || '';
    }

    # 2) If still missing, query Issues for overdue items for this patron
    if (!$has_all->()) {
        my $pid = $data->{PatronID}
            || ($data->{patron} && $data->{patron}->{borrowernumber})
            || ($data->{call} && $data->{call}->{PatronID})
            || ($section->{PatronID});

        $log->info("Attempting to query Issues for patron: " . ($pid || 'NO PID'));

        if ($pid) {
            $log->info("Querying Issues directly for borrowernumber=$pid");
            
            # Use direct SQL query like _ci_overdue_title_for_patron does
            my $dbh = C4::Context->dbh;
            my $sql = q{
                SELECT i.itemnumber, it.biblionumber, b.title, i.date_due
                FROM issues i
                JOIN items it ON it.itemnumber = i.itemnumber
                JOIN biblio b ON b.biblionumber = it.biblionumber
                WHERE i.borrowernumber = ?
                  AND i.returndate IS NULL
                  AND i.date_due < NOW()
                ORDER BY i.date_due ASC
            };
            my $sth = $dbh->prepare($sql);
            $sth->execute($pid);
            
            my @overdue_issues;
            while (my ($itemnumber, $biblionumber, $title, $date_due) = $sth->fetchrow_array) {
                push @overdue_issues, {
                    itemnumber => $itemnumber,
                    biblionumber => $biblionumber,
                    title => $title,
                    date_due => $date_due
                };
            }
            $sth->finish;
            
            $log->info("Found " . scalar(@overdue_issues) . " overdue issues for patron $pid");
            
            if (@overdue_issues) {
                # Use yaml_doc_index to distribute titles across different overdue items
                # This ensures each YAML document gets a different overdue item
                my $yaml_doc_index = $data->{message_type}->{yaml_doc_index} // 0;
                my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                
                # Map different YAML docs to different items (for multi-document YAML)
                my $index = $yaml_doc_index % scalar(@overdue_issues);
                
                $log->info("Message $message_id, YAML doc $yaml_doc_index -> using overdue item at index $index");
                
                my $issue_data = $overdue_issues[$index];
                
                if ($issue_data) {
                    my $title = $issue_data->{title} || '';

                    $section->{itemsID}      ||= $issue_data->{itemnumber} || '';
                    $section->{biblionumber} ||= $issue_data->{biblionumber} || '';
                    $section->{title}        ||= $title;
                    # also useful to surface the actual due date
                    $section->{date}         ||= $issue_data->{date_due} || '';
                    
                    $log->info("Backfill ODUE: Set title to '$title' for message section=$section_name");
                }
            }
        }
    }
    } # end for each section

    return;
}

# --- Added by CirriusImpact v1.1.3 ---
sub _ci_postprocess_messages_with_titles {
    my ($export) = @_;
    return unless $export && ref($export) eq 'HASH';
    my $msgs = $export->{messages} // [];
    for my $m (@$msgs) {
        my $mt = $m->{message_type} || {};
        if (my $sms = $mt->{sms}) {
            if (defined $sms->{title} && $sms->{title} ne '') {
                $sms->{text} = _ci_insert_title_into_text($sms->{text} // '', $sms->{title});
            }
        }
        if (my $call = $mt->{call}) {
            if (defined $call->{title} && $call->{title} ne '') {
                $call->{script} = _ci_insert_title_into_text($call->{script} // '', $call->{title});
            }
        }
    }
}

# Guarded helper definition (avoid "redefined" warnings across reloads)
BEGIN {
    no warnings 'redefine';
    my $fq = 'Koha::Plugin::Com::CirriusImpact::_ci_insert_title_into_text';
    unless (defined &{$fq}) {
        *{$fq} = sub {
            my ($self, $text, $title) = @_;
            return $text if !defined $text || $text eq '';
            return $text if !defined $title || $title eq '';
            # simple placeholder replacement: {{TITLE}} or legacy marker
            $text =~ s/\{\{TITLE\}\}/$title/g;
            $text =~ s/<<biblio\.title>>/$title/g;   # legacy fallback
            return $text;
        };
    }
}

BEGIN {
    no warnings 'redefine';
    if (defined &Koha::Plugin::Com::CirriusImpact::_ci_emit_json && !defined &Koha::Plugin::Com::CirriusImpact::_ci_emit_json_original) {
        *Koha::Plugin::Com::CirriusImpact::_ci_emit_json_original = \&Koha::Plugin::Com::CirriusImpact::_ci_emit_json;
        *Koha::Plugin::Com::CirriusImpact::_ci_emit_json = sub {
            my ($self, $export) = @_;
            _ci_postprocess_messages_with_titles($export);
            return $self->_ci_emit_json_original($export);
        };
    }
}
# --- end added v1.1.3 ---

# --- PREDUE title helpers (match rendered messageText to DB item) ---
sub _ci_normalize_title_for_backfill {
    my ($title) = @_;
    return '' unless defined $title && $title ne '';
    $title =~ s/\s*[\/\:]?\s*$//;
    $title =~ s/^\s+|\s+$//g;
    return $title;
}

sub _ci_titles_match_for_backfill {
    my ($a, $b) = @_;
    $a = _ci_normalize_title_for_backfill($a);
    $b = _ci_normalize_title_for_backfill($b);
    return 0 unless $a ne '' && $b ne '';
    return 1 if $a eq $b;
    return 1 if $a =~ /^\Q$b\E/ || $b =~ /^\Q$a\E/;
    return 0;
}

sub _ci_extract_predue_title_from_message {
    my ($section) = @_;
    return '' unless ref($section) eq 'HASH';

    my $text = '';
    if (defined $section->{script} && $section->{script} ne '') {
        $text = $section->{script};
    } elsif (defined $section->{text} && $section->{text} ne '') {
        $text = $section->{text};
    }
    return '' unless $text ne '';

    my $take = sub {
        my ($candidate) = @_;
        return _ci_normalize_title_for_backfill($candidate);
    };

    if ($text =~ /will be due soon:\s*(.+?)\s*\.(?:\s|$)/iu) {
        return $take->($1);
    }
    if ($text =~ /due soon:\s*(.+?)\s*\.(?:\s|$)/iu) {
        return $take->($1);
    }
    if ($text =~ /(?:is\s+)?now due:\s*(.+?)\s*\.(?:\s|$)/iu) {
        return $take->($1);
    }
    if ($text =~ /:\s*(.+?)\s+is due\b/iu) {
        return $take->($1);
    }
    if ($text =~ /\b(.+?)\s+is due\s+[\d\/\-]/iu) {
        return $take->($1);
    }
    if ($text =~ /:\s*(.+?)\s*\.(?:\s*(?:Thank you|Please|Call|Questions).*)?$/iu) {
        return $take->($1);
    }
    return '';
}

sub _ci_match_predue_upcoming_item {
    my ($upcoming_items, $section, $data, $log) = @_;
    my $title_from_message = _ci_extract_predue_title_from_message($section);
    if ($title_from_message) {
        $log->info("Extracted PREDUE title from message: '$title_from_message'");
        for my $item (@$upcoming_items) {
            if (_ci_titles_match_for_backfill($title_from_message, $item->{title})) {
                $log->info("Matched PREDUE title '$title_from_message' to item " . ($item->{itemnumber} // ''));
                return $item;
            }
        }
        $log->info("No PREDUE DB match for extracted title '$title_from_message'");
    }

    my $yaml_doc_index = $data->{message_type}->{yaml_doc_index} // 0;
    my $index = $yaml_doc_index % scalar(@$upcoming_items);
    my $fallback = $upcoming_items->[$index];
    $log->info("PREDUE fallback to upcoming item index $index (yaml_doc $yaml_doc_index)");
    return $fallback;
}

# --- helper: backfill PREDUE identifiers ---
sub _ci_backfill_predue_identifiers {
    my ($self, $data) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Determine which sections actually exist (not just what transport says)
    # Check all possible transport sections
    my @sections_to_check = ();
    push @sections_to_check, ['call', $data->{call}] if $data->{call} && ref($data->{call}) eq 'HASH';
    push @sections_to_check, ['sms', $data->{sms}] if $data->{sms} && ref($data->{sms}) eq 'HASH';
    push @sections_to_check, ['email', $data->{email}] if $data->{email} && ref($data->{email}) eq 'HASH';
    push @sections_to_check, ['whatsapp', $data->{whatsapp}] if $data->{whatsapp} && ref($data->{whatsapp}) eq 'HASH';
    
    # Process each section that exists
    for my $section_info (@sections_to_check) {
        my ($section_name, $section) = @$section_info;
        
        # Get letter code from the section
        my $letter = $section->{meta} && $section->{meta}->{letter_code} ? $section->{meta}->{letter_code} : ($data->{meta} && $data->{meta}->{letter_code} || '');
        
        $log->info("_ci_backfill_predue_identifiers: section=$section_name, letter=$letter");
        
        # Only work with PREDUE notices (PREDUE and PREDUEDGST)
        next unless (($letter||'') =~ /^PREDUE/);

        my $has_all = sub {
            my $result = ($section->{itemsID} && $section->{biblionumber} && $section->{title});
            $log->info("has_all check: itemsID=" . ($section->{itemsID}||'') . ", biblionumber=" . ($section->{biblionumber}||'') . ", title=" . ($section->{title}||'') . " -> result=" . ($result ? '1' : '0'));
            return $result;
        };

        # If we already have all data, nothing to do for this transport section
        next if $has_all->();

        # Get patron ID
        my $pid = $data->{PatronID}
            || ($data->{patron} && $data->{patron}->{borrowernumber})
            || ($data->{call} && $data->{call}->{PatronID})
            || ($section->{PatronID});

        $log->info("Attempting to query upcoming due items for patron: " . ($pid || 'NO PID'));

        if ($pid) {
            $log->info("Querying upcoming due items for borrowernumber=$pid");
            
            # Use direct SQL query to get upcoming due items (similar to advance_notices.pl)
            my $dbh = C4::Context->dbh;
            my $sql = q{
                SELECT i.itemnumber, it.biblionumber, b.title, i.date_due, i.issue_id
                FROM issues i
                JOIN items it ON it.itemnumber = i.itemnumber
                JOIN biblio b ON b.biblionumber = it.biblionumber
                WHERE i.borrowernumber = ?
                  AND i.date_due IS NOT NULL
                ORDER BY i.date_due ASC
                LIMIT 10
            };
            my $sth = $dbh->prepare($sql);
            $sth->execute($pid);
            my @upcoming_items;
            while (my ($itemnumber, $biblionumber, $title, $date_due, $issue_id) = $sth->fetchrow_array) {
                push @upcoming_items, {
                    itemnumber => $itemnumber,
                    biblionumber => $biblionumber,
                    title => $title,
                    date_due => $date_due,
                    issue_id => $issue_id
                };
                $log->info("Found item: $itemnumber, title: $title, due: $date_due");
            }
            $sth->finish;
            
            $log->info("Found " . scalar(@upcoming_items) . " upcoming due items for patron $pid");
            
            if (@upcoming_items) {
                # For PREDUE messages, populate the data directly from the database
                # since the template variables are often empty
                
                # Check if this is a digest message (PREDUEDGST) or single message (PREDUE)
                if ($letter =~ /DGST$/) {
                    # For digest messages, use the first item but try to build a proper digest message
                    my $matched_item = $upcoming_items[0];
                    $log->info("Using first upcoming item " . $matched_item->{itemnumber} . " for PREDUEDGST backfill");
                    
                    if ($matched_item) {
                        my $title = $matched_item->{title} || '';
                        $section->{itemsID}      ||= $matched_item->{itemnumber} || '';
                        $section->{biblionumber} ||= $matched_item->{biblionumber} || '';
                        $section->{title}        ||= $title;
                        $section->{date}         ||= $matched_item->{date_due} || '';
                        
                        my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                        $log->info("Backfill PREDUEDGST: Set title to '$title' for message $message_id section=$section_name");
                        
                        # For digest messages, try to build a proper message with all items
                        if ($section->{text} && $section->{text} =~ /is due \./) {
                            my $new_text = $section->{text};
                            my $due_shown = $self->_ci_display_date($matched_item->{date_due});
                            if (scalar(@upcoming_items) > 1) {
                                # Build digest message with multiple items
                                my @titles = map { $_->{title} } @upcoming_items;
                                my $titles_str = join('; ', @titles);
                                $new_text =~ s/is due \./are due $due_shown/;
                                $new_text =~ s/:\s+are due/: $titles_str are due/;
                            } else {
                                # Single item message
                                $new_text =~ s/is due \./is due $due_shown/;
                                $new_text =~ s/:\s+is due/: $title is due/;
                            }
                            $section->{text} = $new_text;
                            $log->info("Updated digest message text to: '$new_text'");
                        }
                    }
                } else {
                    # Single PREDUE: match rendered text/script to the correct upcoming item
                    my $matched_item = _ci_match_predue_upcoming_item(\@upcoming_items, $section, $data, $log);
                    $log->info("Using upcoming item " . ($matched_item->{itemnumber} // '') . " for PREDUE backfill");
                    
                    if ($matched_item) {
                        my $title = $matched_item->{title} || '';
                        $section->{itemsID}      ||= $matched_item->{itemnumber} || '';
                        $section->{biblionumber} ||= $matched_item->{biblionumber} || '';
                        $section->{title}        ||= $title;
                        $section->{date}         ||= $matched_item->{date_due} || '';
                        
                        my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                        $log->info("Backfill PREDUE: Set title to '$title' for message $message_id section=$section_name");
                        
                        # Also try to update the message text if it's empty or has empty variables
                        if ($section->{text} && $section->{text} =~ /is due \./) {
                            my $new_text = $section->{text};
                            my $due_shown = $self->_ci_display_date($matched_item->{date_due});
                            $new_text =~ s/is due \./is due $due_shown/;
                            $new_text =~ s/:\s+is due/: $title is due/;
                            $section->{text} = $new_text;
                            $log->info("Updated message text to: '$new_text'");
                        }
                    }
                }
            }
        }
    }
    return;
}

# --- helper: backfill additional message types ---
sub _ci_backfill_additional_identifiers {
    my ($self, $data) = @_;
    my $log = Koha::Logger->get({ interace => 'plugin', category => 'CirriusImpact', prefix => 0 });
    
    # Determine which sections actually exist (not just what transport says)
    # Check all possible transport sections
    my @sections_to_check = ();
    push @sections_to_check, ['call', $data->{call}] if $data->{call} && ref($data->{call}) eq 'HASH';
    push @sections_to_check, ['sms', $data->{sms}] if $data->{sms} && ref($data->{sms}) eq 'HASH';
    push @sections_to_check, ['email', $data->{email}] if $data->{email} && ref($data->{email}) eq 'HASH';
    push @sections_to_check, ['whatsapp', $data->{whatsapp}] if $data->{whatsapp} && ref($data->{whatsapp}) eq 'HASH';
    
    # Process each section that exists
    for my $section_info (@sections_to_check) {
        my ($section_name, $section) = @$section_info;
        
        # Get letter code from the section
        my $letter = $section->{meta} && $section->{meta}->{letter_code} ? $section->{meta}->{letter_code} : ($data->{meta} && $data->{meta}->{letter_code} || '');
        $letter = _ci_base_letter_code($letter);
        
        $log->info("_ci_backfill_additional_identifiers: section=$section_name, letter=$letter");
        
        # Only work with the new message types
        next unless (($letter||'') =~ /^(HOLD|HOLD_CHANGED|HOLD_REMINDER|HOLD_SLIP|MEMBERSHIP_EXPIRY|MEMBERSHIP_RENEWED|RENEWAL|AUTO_RENEWALS|AUTO_RENEWALS_DGST|WELCOME|ACCOUNT_CREDIT|ACCOUNT_DEBIT|ACCOUNT_PAYMENT|ACCOUNT_WRITEOFF|ACCOUNTS_SUMMARY|HOLDPLACED|HOLDPLACED_PATRON|HOLDDGST)$/);
        
        $log->info("Processing $letter message in _ci_backfill_additional_identifiers");

        my $has_all = sub {
            my $result = ($section->{itemsID} && $section->{biblionumber} && $section->{title});
            $log->info("has_all check: itemsID=" . ($section->{itemsID}||'') . ", biblionumber=" . ($section->{biblionumber}||'') . ", title=" . ($section->{title}||'') . " -> result=" . ($result ? '1' : '0'));
            return $result;
        };

        # If we already have all data, nothing to do
        return if $has_all->();

        # Get patron ID
        my $pid = $data->{PatronID}
            || ($data->{patron} && $data->{patron}->{borrowernumber})
            || ($data->{call} && $data->{call}->{PatronID})
            || ($section->{PatronID});

        $log->info("Attempting to query data for patron: " . ($pid || 'NO PID') . " for message type: $letter");

        if ($pid) {
            my $dbh = C4::Context->dbh;
            my $matched_item;
            
            # Handle different message types
            if ($letter eq 'HOLD' || $letter eq 'HOLD_SLIP' || $letter =~ /^HOLD_(CHANGED|REMINDER)$/) {
                # For HOLD / HOLD_SLIP messages, query the reserves table
                $log->info("Querying holds for borrowernumber=$pid");
                # Try to get reserve_id from the message content by querying the database
                my $reserve_id = '';
                my $message_id = $section->{meta}->{message_id} || '';
                
                if ($message_id) {
                    # Query the message_queue table to get the original content
                    my $content_sql = q{SELECT content FROM message_queue WHERE message_id = ?};
                    my $content_sth = $dbh->prepare($content_sql);
                    $content_sth->execute($message_id);
                    if (my ($content) = $content_sth->fetchrow_array) {
                        if ($content && $content =~ /hold:\s*(\d+)/) {
                            $reserve_id = $1;
                        }
                        $log->info("Extracted reserve_id: $reserve_id from message_id: $message_id");
                    } else {
                        $log->info("No content found for message_id $message_id");
                    }
                    $content_sth->finish;
                } else {
                    $log->info("No message_id available for reserve_id extraction");
                }
                
                my $sql;
                my @params;
                
                if ($reserve_id) {
                    # If we have a specific reserve_id, query for that specific hold
                    $sql = q{
                        SELECT r.reserve_id, r.biblionumber, b.title, r.reservedate, r.expirationdate, r.itemnumber
                        FROM reserves r
                        JOIN biblio b ON b.biblionumber = r.biblionumber
                        WHERE r.borrowernumber = ?
                          AND r.reserve_id = ?
                          AND r.found = 'W'
                    };
                    @params = ($pid, $reserve_id);
                } else {
                    # Fallback to getting the first hold if no reserve_id
                    $sql = q{
                        SELECT r.reserve_id, r.biblionumber, b.title, r.reservedate, r.expirationdate, r.itemnumber
                        FROM reserves r
                        JOIN biblio b ON b.biblionumber = r.biblionumber
                        WHERE r.borrowernumber = ?
                          AND r.found = 'W'
                        ORDER BY r.reservedate ASC
                        LIMIT 1
                    };
                    @params = ($pid);
                }
                
                my $sth = $dbh->prepare($sql);
                $sth->execute(@params);
                if (my ($reserve_id, $biblionumber, $title, $reservedate, $expirationdate, $itemnumber) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $itemnumber,
                        biblionumber => $biblionumber,
                        title => $title,
                        date => $expirationdate,
                        expirationdate => $expirationdate
                    };
                    $log->info("Found hold: $reserve_id, itemnumber: $itemnumber, title: $title, hold till: $expirationdate");
                } else {
                    $log->info("No hold found for borrowernumber=$pid" . ($reserve_id ? " with reserve_id=$reserve_id" : ""));
                }
                $sth->finish;
                
            } elsif ($letter =~ /^MEMBERSHIP_(EXPIRY|RENEWED)$/) {
                # For membership messages, query the borrowers table
                $log->info("Querying membership info for borrowernumber=$pid");
                my $sql = q{
                    SELECT b.borrowernumber, b.cardnumber, b.firstname, b.surname, b.dateexpiry, b.dateenrolled
                    FROM borrowers b
                    WHERE b.borrowernumber = ?
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                if (my ($borrowernumber, $cardnumber, $firstname, $surname, $dateexpiry, $dateenrolled) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $borrowernumber,
                        biblionumber => $borrowernumber,
                        title => "$firstname $surname",
                        date => $dateexpiry,
                        cardnumber => $cardnumber,
                        dateenrolled => $dateenrolled
                    };
                    $log->info("Found membership: $borrowernumber, name: $firstname $surname, expires: $dateexpiry");
                }
                $sth->finish;
                
            } elsif ($letter eq 'RENEWAL' || $letter eq 'AUTO_RENEWALS' || $letter eq 'AUTO_RENEWALS_DGST') {
                # For renewal / auto-renewal messages, query current issues.
                # Digest variants pull multiple items; single variants pull one.
                my $is_digest = ($letter =~ /DGST$/) ? 1 : 0;
                $log->info("Querying current issues for borrowernumber=$pid (letter=$letter, digest=$is_digest)");
                my $sql = q{
                    SELECT i.itemnumber, it.biblionumber, b.title, i.date_due, i.issue_id
                    FROM issues i
                    JOIN items it ON it.itemnumber = i.itemnumber
                    JOIN biblio b ON b.biblionumber = it.biblionumber
                    WHERE i.borrowernumber = ?
                    ORDER BY i.date_due ASC
                };
                $sql .= $is_digest ? ' LIMIT 50' : ' LIMIT 1';
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                my @rows;
                while (my ($itemnumber, $biblionumber, $title, $date_due, $issue_id) = $sth->fetchrow_array) {
                    push @rows, {
                        itemnumber   => $itemnumber,
                        biblionumber => $biblionumber,
                        title        => $title,
                        date_due     => $date_due,
                        issue_id     => $issue_id,
                    };
                }
                $sth->finish;

                if (@rows) {
                    my $first = $rows[0];
                    if ($is_digest && @rows > 1) {
                        my @titles      = grep { defined && $_ ne '' } map { $_->{title} } @rows;
                        my @itemnumbers = grep { defined && $_ ne '' } map { $_->{itemnumber} } @rows;
                        my @raw_dates   = grep { defined && $_ ne '' } map { $_->{date_due} } @rows;
                        $matched_item = {
                            itemnumber      => $first->{itemnumber},
                            biblionumber    => $first->{biblionumber},
                            title           => $first->{title},
                            date            => $first->{date_due},
                            issue_id        => $first->{issue_id},
                            all_titles      => \@titles,
                            all_itemnumbers => \@itemnumbers,
                            all_dates       => \@raw_dates,
                        };
                        $log->info("Found " . scalar(@rows) . " renewal items for digest message, first: " . $first->{itemnumber});
                    } else {
                        $matched_item = {
                            itemnumber   => $first->{itemnumber},
                            biblionumber => $first->{biblionumber},
                            title        => $first->{title},
                            date         => $first->{date_due},
                            issue_id     => $first->{issue_id},
                        };
                        $log->info("Found renewal item: " . $first->{itemnumber} . ", title: " . $first->{title} . ", due: " . $first->{date_due});
                    }
                } else {
                    $log->info("No current issues found for borrowernumber=$pid");
                }

            } elsif ($letter eq 'WELCOME') {
                # For welcome messages, query borrower info
                $log->info("Querying borrower info for borrowernumber=$pid");
                my $sql = q{
                    SELECT b.borrowernumber, b.cardnumber, b.firstname, b.surname, b.dateenrolled, b.branchcode
                    FROM borrowers b
                    WHERE b.borrowernumber = ?
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                if (my ($borrowernumber, $cardnumber, $firstname, $surname, $dateenrolled, $branchcode) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $borrowernumber,
                        biblionumber => $borrowernumber,
                        title => "$firstname $surname",
                        date => $dateenrolled,
                        cardnumber => $cardnumber,
                        branchcode => $branchcode
                    };
                    $log->info("Found welcome patron: $borrowernumber, name: $firstname $surname, enrolled: $dateenrolled");
                }
                $sth->finish;
                
            } elsif ($letter =~ /^ACCOUNT_(CREDIT|DEBIT|PAYMENT|WRITEOFF)$/) {
                # For account messages, query accountlines table
                $log->info("Querying account info for borrowernumber=$pid");
                my $sql = q{
                    SELECT al.accountlines_id, al.borrowernumber, al.amount, al.description, al.date, al.amountoutstanding
                    FROM accountlines al
                    WHERE al.borrowernumber = ?
                    ORDER BY al.date DESC
                    LIMIT 1
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                if (my ($accountlines_id, $borrowernumber, $amount, $description, $date, $amountoutstanding) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $accountlines_id,
                        biblionumber => $borrowernumber,
                        title => $description || "Account transaction",
                        date => $date,
                        amount => $amount,
                        amountoutstanding => $amountoutstanding
                    };
                    $log->info("Found account transaction: $accountlines_id, amount: $amount, description: $description");
                }
                $sth->finish;
                
            } elsif ($letter eq 'ACCOUNTS_SUMMARY') {
                # For accounts summary, query total outstanding balance
                $log->info("Querying accounts summary for borrowernumber=$pid");
                my $sql = q{
                    SELECT SUM(al.amountoutstanding) as total_balance, COUNT(al.accountlines_id) as transaction_count
                    FROM accountlines al
                    WHERE al.borrowernumber = ? AND al.amountoutstanding > 0
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                if (my ($total_balance, $transaction_count) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $pid,
                        biblionumber => $pid,
                        title => "Account Summary",
                        date => scalar(localtime()),
                        total_balance => $total_balance || 0,
                        transaction_count => $transaction_count || 0
                    };
                    $log->info("Found accounts summary: total balance: $total_balance, transactions: $transaction_count");
                }
                $sth->finish;
                
            } elsif ($letter =~ /^HOLDPLACED(_PATRON)?$/) {
                # For hold placed messages, query the most recent hold
                $log->info("Querying recent hold for borrowernumber=$pid");
                my $sql = q{
                    SELECT r.reserve_id, r.biblionumber, b.title, r.reservedate, r.expirationdate, r.itemnumber
                    FROM reserves r
                    JOIN biblio b ON b.biblionumber = r.biblionumber
                    WHERE r.borrowernumber = ?
                    ORDER BY r.reservedate DESC
                    LIMIT 1
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                if (my ($reserve_id, $biblionumber, $title, $reservedate, $expirationdate, $itemnumber) = $sth->fetchrow_array) {
                    $matched_item = {
                        itemnumber => $itemnumber,
                        biblionumber => $biblionumber,
                        title => $title,
                        date => $expirationdate,
                        expirationdate => $expirationdate
                    };
                    $log->info("Found hold placed: $reserve_id, itemnumber: $itemnumber, title: $title, hold till: $expirationdate");
                }
                $sth->finish;
                
            } elsif ($letter eq 'HOLDDGST') {
                # For HOLDDGST messages, query all waiting holds (holds that are ready for pickup)
                $log->info("Querying waiting holds for borrowernumber=$pid");
                my $sql = q{
                    SELECT r.reserve_id, r.biblionumber, b.title, r.waitingdate, r.expirationdate, r.itemnumber
                    FROM reserves r
                    JOIN biblio b ON b.biblionumber = r.biblionumber
                    WHERE r.borrowernumber = ? AND r.found = 'W'
                    ORDER BY r.waitingdate DESC
                };
                my $sth = $dbh->prepare($sql);
                $sth->execute($pid);
                my @rows;
                while (my ($reserve_id, $biblionumber, $title, $waitingdate, $expirationdate, $itemnumber) = $sth->fetchrow_array) {
                    my $use_date = $expirationdate || $waitingdate || '';
                    push @rows, {
                        reserve_id         => $reserve_id,
                        biblionumber       => $biblionumber,
                        title              => $title,
                        waitingdate        => $waitingdate,
                        expirationdate     => $expirationdate,
                        itemnumber         => $itemnumber,
                        selected_date      => $use_date,
                    };
                }
                $sth->finish;

                if (@rows) {
                    my $first = $rows[0];
                    my @titles       = grep { defined && $_ ne '' } map { $_->{title} } @rows;
                    my @itemnumbers  = grep { defined && $_ ne '' } map { $_->{itemnumber} } @rows;
                    my @raw_dates    = grep { defined && $_ ne '' } map { $_->{selected_date} } @rows;
                    my $primary_date = $raw_dates[0] // '';

                    $matched_item = {
                        itemnumber        => $itemnumbers[0] // $first->{itemnumber},
                        biblionumber      => $first->{biblionumber},
                        title             => $first->{title},
                        date              => $primary_date,
                        expirationdate    => $first->{expirationdate},
                        all_titles        => \@titles,
                        all_itemnumbers   => \@itemnumbers,
                        all_dates         => \@raw_dates,
                    };

                    $log->info("Found " . scalar(@rows) . " waiting holds for borrowernumber=$pid");
                } else {
                    $log->info("No waiting holds found for borrowernumber=$pid");
                }
            }
            
            # Populate the section with found data
            if ($matched_item) {
                my $primary_title = $matched_item->{title} || '';
                my $items_id_value = '';
                my $has_multiple_items = $matched_item->{all_itemnumbers} && ref($matched_item->{all_itemnumbers}) eq 'ARRAY' && @{$matched_item->{all_itemnumbers}} > 1;
                my $has_multiple_titles = $matched_item->{all_titles} && ref($matched_item->{all_titles}) eq 'ARRAY' && @{$matched_item->{all_titles}} > 1;
                my $has_multiple_dates = $matched_item->{all_dates} && ref($matched_item->{all_dates}) eq 'ARRAY' && @{$matched_item->{all_dates}} > 1;

                if ($has_multiple_items) {
                    $items_id_value = join('; ', @{$matched_item->{all_itemnumbers}});
                } else {
                    $items_id_value = $matched_item->{itemnumber} || '';
                }

                my $title_value = '';
                if ($has_multiple_titles) {
                    $title_value = join('; ', @{$matched_item->{all_titles}});
                } else {
                    $title_value = $matched_item->{title} || '';
                }

                my $date_value = '';
                if ($has_multiple_dates) {
                    my @candidates;
                    for my $raw (@{$matched_item->{all_dates}}) {
                        next unless defined $raw && $raw ne '';
                        my $dt;
                        eval { $dt = dt_from_string($raw); };
                        my $formatted = $self->_format_date($raw);
                        push @candidates, {
                            raw       => $raw,
                            dt        => $dt,
                            formatted => $formatted,
                        } if defined $formatted && $formatted ne '';
                    }
                    if (@candidates) {
                        @candidates = sort {
                            ($a->{dt} && $b->{dt}) ? DateTime->compare($a->{dt}, $b->{dt})
                                                   : ($a->{raw} cmp $b->{raw})
                        } @candidates;
                        $date_value = $candidates[0]->{formatted};
                    } else {
                        my $fallback_raw = $matched_item->{date} || '';
                        $date_value = $self->_format_date($fallback_raw);
                    }
                } else {
                    my $raw_date = $matched_item->{date} || '';
                    $date_value = $self->_format_date($raw_date);
                }

                if ($has_multiple_items) {
                    $section->{itemsID} = $items_id_value;
                } else {
                    $section->{itemsID} ||= $items_id_value;
                }
                $section->{biblionumber} ||= $matched_item->{biblionumber} || '';
                if ($has_multiple_titles) {
                    $section->{title} = $title_value;
                } else {
                    $section->{title} ||= $title_value;
                }
                if ($has_multiple_dates) {
                    $section->{date} = $date_value;
                } else {
                    $section->{date} ||= $date_value;
                }

                if ($matched_item->{all_itemnumbers} && ref($matched_item->{all_itemnumbers}) eq 'ARRAY' && @{$matched_item->{all_itemnumbers}}) {
                    $section->{itemsID_list} = [ @{$matched_item->{all_itemnumbers}} ];
                }
                if ($matched_item->{all_titles} && ref($matched_item->{all_titles}) eq 'ARRAY' && @{$matched_item->{all_titles}}) {
                    $section->{title_list} = [ @{$matched_item->{all_titles}} ];
                }
                if ($matched_item->{all_dates} && ref($matched_item->{all_dates}) eq 'ARRAY' && @{$matched_item->{all_dates}}) {
                    my @formatted = map { $self->_format_date($_) } @{$matched_item->{all_dates}};
                    @formatted = grep { defined $_ && $_ ne '' } @formatted;
                    $section->{date_list} = \@formatted if @formatted;
                }
                
                my $message_id = $section->{meta}->{message_id} || $data->{message_type}->{message_id} || 0;
                my $raw_log_date = $matched_item->{date} || '';
                $log->info("Backfill $letter: Set title to '$title_value', date to '$date_value' (raw: '$raw_log_date') for message $message_id section=$section_name");
                
                # Try to update message text if it has empty variables
                if ($section->{text} && $section->{text} =~ /(is due|expires|renewed|welcome)/i) {
                    my $new_text = $section->{text};
                    # Replace common empty patterns
                    $new_text =~ s/:\s+is due/: $primary_title is due/;
                    $new_text =~ s/:\s+expires/: $primary_title expires/;
                    $new_text =~ s/:\s+renewed/: $primary_title renewed/;
                    $new_text =~ s/:\s+welcome/: $primary_title welcome/;
                    $section->{text} = $new_text;
                    $log->info("Updated $letter message text to: '$new_text'");
                }
            }
        }
    }
    return;
}

1;
