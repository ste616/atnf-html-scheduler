#!/usr/bin/perl -wT

use CGI qw (:standard);
#use CGI::Carp qw( fatalsToBrowser );
use CGI::Carp;
use JSON;
use DateTime;
use Fcntl qw(:flock);
use File::Temp qw(tempfile);
use strict;

$CGI::POST_MAX = 2500000;
$CGI::DISABLE_UPLOADS = 1;

my $q = CGI->new;
my $root_dir = "/n/ste616/usr/schedules";
$ENV{"PATH"} = "/bin:/usr/bin";

print $q->header(
    -type => "application/json"
    );

my $reqcheck = $q->param('request');
# Check against allowed request types.
my @allowed_requests = ( "load", "loadtime", "save", "listsemesters",
			 "authenticate", "listobservatories", "updateObservatories" );
my $reqtype = "";
for (my $i = 0; $i <= $#allowed_requests; $i++) {
    if ($reqcheck eq $allowed_requests[$i]) {
	$reqtype = $allowed_requests[$i];
	last;
    }
}
if ($reqtype eq "") {
    exit;
}

# We can't really sanitise the schedule string, since it can have all sorts
# of things in there. But this string is never executed or acted upon, just
# written to file.
my $schedstring = $q->param('schedule');

# Get the list of observatories.
my @observatories = &listObservatories();
my $obscheck = $q->param('observatory');
my $obs;
    if ($reqtype ne "updateObservatories") {
	# Check if the observatory is one we know about and still safe for filenames.
	for (my $i = 0; $i <= $#observatories; $i++) {
	    if (defined $obscheck && defined $observatories[$i]->{'id'} &&
		$obscheck eq $observatories[$i]->{'id'}) {
		my $safe = &sanitise_input($observatories[$i]->{'id'});
		$obs = $safe if ($safe ne "" && $safe eq $obscheck);
		last;
	    }
	}
    } else {
	# We sanitise the name of the new observatory.
	$obs = &sanitise_input($obscheck);
    }

my $term = &sanitise_input(scalar($q->param('term')));
if (!defined $term) {
    $term = "";
}
my $errstring = "";

if ($reqtype eq "load") {
    print &loadLatest($obs, $term)."\n";
} elsif ($reqtype eq "loadtime") {
    my $jstring = &loadLatest($obs, $term);
    my $j = eval { from_json($jstring) };
    my $oj = ($@ || ref($j) ne 'HASH') ? { 'error' => 'Invalid schedule JSON' } : { 'modificationTime' => $j->{'modificationTime'} };
    my $ojstring = to_json($oj);
    print $ojstring."\n";
} elsif ($reqtype eq "save") {
    my $retjson = { 'action' => 'save' };
    if (!&isAuthenticated(scalar($q->param('auth')))) {
	$retjson->{'error'} = "Authentication required.";
    } elsif (!defined $schedstring) {
	$retjson->{'error'} = "No schedule given.";
    } else {
	my $rv = &saveSchedule($obs, $term, $schedstring);
	if ($rv == 1) {
	    $retjson->{"error"} = "Unable to save: ".$errstring;
	} else {
	    $retjson->{"status"} = "Success.";
	}
    }
    print to_json($retjson)."\n";
} elsif ($reqtype eq "listsemesters") {
    my $retjson = { 'action' => 'listsemesters', 'obs' => $obs };
    my @semesters = &listSemesters($obs);
    $retjson->{'semesters'} = \@semesters;
    print to_json($retjson)."\n";
} elsif ($reqtype eq "authenticate") {
    my $retjson = { 'authenticated' => &isAuthenticated(scalar($q->param('auth'))) ? 1 : 0 };
    print to_json($retjson)."\n";
} elsif ($reqtype eq "listobservatories") {
    my $retjson = { 'action' => 'listobservatories' };
    $retjson->{'observatories'} = \@observatories;
    print to_json($retjson)."\n";
} elsif ($reqtype eq "updateObservatories") {
    my $retjson = { 'action' => "writeobservatories" };
    if (!&isAuthenticated(scalar($q->param('auth')))) {
	$retjson->{'success'} = 0;
	$retjson->{'error'} = "Authentication required.";
    } elsif (!&writeObservatories($q->param('observatories'))) {
	$retjson->{'success'} = 0;
	$retjson->{'error'} = "Invalid observatories payload.";
    } else {
	$retjson->{'success'} = 1;
    }
    print to_json($retjson)."\n";
}

sub isAuthenticated($) {
    my $candidate = shift;
    return 0 if (!defined $candidate || $candidate eq "");
    my @authtokens = &loadAuthFile();
    my $matched = 0;
    for my $tok (@authtokens) {
	next if ($tok eq "");
	if (length($candidate) == length($tok)) {
	    my $diff = 0;
	    for (my $i = 0; $i < length($tok); $i++) {
		$diff |= ord(substr($candidate, $i, 1)) ^ ord(substr($tok, $i, 1));
	    }
	    $matched = 1 if ($diff == 0);
	}
    }
    return $matched;
}

sub loadAuthFile() {
    my $authfile = $root_dir."/.auth";
    open(A, "<", $authfile) or return ();
    my @authtokens;
    while(<A>) {
	chomp(my $line = $_);
	push @authtokens, $line;
    }
    close(A);

    return @authtokens;
}

sub loadLatest($$) {
    my $obs = shift;
    my $term = shift;

    return "{}" if (!defined $obs || $obs eq "");
    my $pattern = $root_dir."/schedule-$obs";
    if ($term ne "") {
	$pattern .= "-$term";
    }
    $pattern .= "*.json";
    # Avoid spawning a shell; use glob() and sort by mtime descending.
    my @files = sort { ((stat($b))[9] || 0) <=> ((stat($a))[9] || 0) } glob($pattern);
    return "{}" if (!@files);
    my $jsonfile = $files[0];
    open(J, "<", $jsonfile) or return "{}";
    my $json_content = do { local $/; <J> };
    close(J);
    return defined $json_content ? $json_content : "{}";
}

sub listSemesters($) {
    my $obs = shift;
    
    # Return a list of the semesters that we have schedules for (no shell).
    my @semesters;
    return @semesters if (!defined $obs || $obs eq "");
    my @files = sort { ((stat($b))[9] || 0) <=> ((stat($a))[9] || 0) }
                glob($root_dir."/schedule-$obs*.json");
    for my $line (@files) {
	if (($line =~ /schedule\-\Q$obs\E\-(.*)\-.*\.json$/) ||
	    ($line =~ /schedule\-\Q$obs\E\-([^-]*)\.json$/)) {
	    my $s = $1;
	    my $sf = 0;
	    for (my $i = 0; $i <= $#semesters; $i++) {
		if ($semesters[$i] eq $s) {
		    $sf = 1;
		    last;
		}
	    }
	    if ($sf == 0) {
		push @semesters, $s;
	    }
	}
    }

    return @semesters;
}

sub writeObservatories($) {
    my $obsarrjson = shift;
    return 0 if (!defined $obsarrjson || $obsarrjson eq "");
    my $obsarr = eval { from_json($obsarrjson) };
    return 0 if ($@ || ref($obsarr) ne 'ARRAY');
    for my $o (@$obsarr) {
	return 0 if (ref($o) ne 'HASH');
	my $id = defined $o->{'id'} ? $o->{'id'} : "";
	my $safe_id = &sanitise_input($id);
	return 0 if ($safe_id eq "" || $safe_id ne $id);
    }
    my $jsonfile = $root_dir."/.observatories";
    my $obsobj = { "observatories" => $obsarr };
    my ($tfh, $tname) = tempfile(".observatories.XXXXXX", DIR => $root_dir, UNLINK => 0);
    return 0 if (!$tfh);
    flock($tfh, LOCK_EX);
    print $tfh to_json($obsobj);
    close($tfh) or do { unlink($tname); return 0; };
    chmod 0644, $tname;
    rename($tname, $jsonfile) or do { unlink($tname); return 0; };
    return 1;
}

sub listObservatories() {
    # Return a list of the observatories we know about.
    my $jsonfile = $root_dir."/.observatories";
    open(J, "<", $jsonfile) or return ();
    my $jcontent = do { local $/; <J> };
    close(J);
    return () if (!defined $jcontent || $jcontent eq "");

    my $jobj = eval { from_json($jcontent) };
    return () if ($@ || ref($jobj) ne 'HASH' || ref($jobj->{'observatories'}) ne 'ARRAY');
    return @{$jobj->{'observatories'}};
}

sub saveSchedule($$$) {
    my $obs = shift;
    my $term = shift;
    my $schedstring = shift;

    # Check that what we have is actually a schedule.
    my $cjson = eval { from_json($schedstring) };
    if ($@ || ref($cjson) ne 'HASH') {
	$errstring = "invalid JSON schedule";
	return 1;
    }
    #print Dumper $cjson;
    my $outobs = &sanitise_input($cjson->{'program'}->{'observatory'}->{'observatory'});
    my $outterm = &sanitise_input($cjson->{'program'}->{'term'}->{'term'});
    if (($outobs eq "") || ($outterm eq "")) {
	# Bad schedule.
	$errstring = "bad schedule\n";
	return 1;
    } elsif (($obs ne $outobs) || ($term ne $outterm)) {
	if ($obs ne $outobs) {
	    $errstring = "unmatched observatory ".$obs." cf ".
		$outobs;
	} else {
	    $errstring = "unmatched semester ".$term." cf ".
		$outterm;
	}
	#$errstring = "unmatched schedule\n";
	return 1;
    }
    
    # Create a new file atomically (avoiding 1-second collisions and partial writes).
    my $ndate = DateTime->now();
    my $base = sprintf("%s/schedule-%s-%s-%4d%02d%02d_%02d%02d%02d",
		       $root_dir,
		       $obs,
		       $term,
		       $ndate->year(), $ndate->month(), $ndate->day(),
		       $ndate->hour(),
		       $ndate->minute(), $ndate->second());
    my $outfile = $base.".json";
    my $seq = 1;
    while (-e $outfile) {
	$outfile = sprintf("%s_%d.json", $base, $seq++);
    }
    my ($tfh, $tname) = eval { tempfile(".sched.XXXXXX", DIR => $root_dir, UNLINK => 0) };
    return 1 if ($@ || !$tfh);
    flock($tfh, LOCK_EX);
    print $tfh $schedstring."\n";
    close($tfh) or do { unlink($tname); return 1; };
    chmod 0644, $tname;
    rename($tname, $outfile) or do { unlink($tname); return 1; };

    return 0;
}

sub sanitise_input {
    my $u = shift;

    if (!defined $u) {
	return "";
    }
    
    # Restrict identifiers used in filenames to safe characters only.
    $u =~ s/[^a-zA-Z0-9_-]//g;

    my $c = "";
    if ($u =~ /\A([a-zA-Z0-9_-]+)\z/) {
	$c = $1;
    }

    # Put in a length limit of 40 characters.
    if (length($c) > 40) {
	# This is bad and we kill it.
	$c = "";
    }
    
    return $c;
}
