Name:             kafka
Summary:          Apache Kafka is an open-source stream-processing software platform
Version:          4.4.0
Release:          1%{?dist}
License:          Apache (v2)
Group:            Applications
URL:              https://kafka.apache.org
BuildRequires:    git
BuildRequires:    java-25-openjdk-devel
BuildRequires:    systemd-rpm-macros
Requires:         java-25-openjdk-headless
Requires(post):   systemd
Requires(postun): systemd
Requires(preun):  systemd
Source0:          http://archive.apache.org/dist/%{name}/%{version}/%{name}-%{version}-src.tgz
Source1:          kafka.service
Patch0:           0001-move_config_to_etc.patch
Source2:          kafka.sysusers
Provides:         kafka
BuildRoot:        %{_tmppath}/%{name}-%{version}-root


%global debug_package %{nil}
%define __jar_repack 0
%define etc_kafka %{_sysconfdir}/kafka
%define kafka_home /opt/kafka
%define kafka_group %{name}
%define kafka_user %{name}
%{?sysusers_requires_compat}


%description
Kafka® is used for building real-time data pipelines and streaming apps. It is horizontally scalable, fault-tolerant, wicked fast, and runs in production in thousands of companies.


%pre
%sysusers_create_compat %{SOURCE2}


%prep
%autosetup -n %{name}-%{version}-src -S git


%build
./gradlew jar


%install
mkdir -p %{buildroot}%{etc_kafka}
mkdir -p %{buildroot}%{etc_kafka}/config
mkdir -p %{buildroot}%{etc_kafka}/keystore
mkdir -p %{buildroot}%{kafka_home}
mkdir -p %{buildroot}%{kafka_home}/libs
mkdir -p %{buildroot}%{_localstatedir}/log/kafka
mkdir -p %{buildroot}%{_sharedstatedir}/kafka

rm -rf bin/windows
cp LICENSE %{buildroot}%{kafka_home}
cp NOTICE %{buildroot}%{kafka_home}
cp -r bin %{buildroot}%{kafka_home}
cp -r config %{buildroot}%{etc_kafka}/config-sample
cp config/log4j2.yaml %{buildroot}%{etc_kafka}/config
cp config/server.properties %{buildroot}%{etc_kafka}/config
cp config/tools-log4j2.yaml %{buildroot}%{etc_kafka}/config
cp -n */build/libs/* %{buildroot}%{kafka_home}/libs
cp -n */build/dependant-libs*/* %{buildroot}%{kafka_home}/libs
cp -n */*/build/libs/* %{buildroot}%{kafka_home}/libs
cp -n */*/build/dependant-libs*/* %{buildroot}%{kafka_home}/libs

# Remove Kafka Connect and Jetty dependencies
rm -rf %{buildroot}%{kafka_home}/bin/connect-*.sh
rm -rf %{buildroot}%{kafka_home}/libs/connect-*.jar
rm -rf %{buildroot}%{kafka_home}/libs/jetty-*.jar


# Install systemd units
install -m755 -d %{buildroot}%{_unitdir}
install -pm644 %SOURCE1 %{buildroot}%{_unitdir}/

# Install the sysuser config file
install -p -D -m 0644 %{SOURCE2} %{buildroot}%{_sysusersdir}/kafka.conf


%files
%defattr(-,root,root)
%{_unitdir}/kafka.service
%{kafka_home}
%config(noreplace) %attr(-, %{kafka_user}, %{kafka_group}) %{etc_kafka}
%config %attr(-, %{kafka_user}, %{kafka_group}) %{_sharedstatedir}/kafka
%config %attr(-, %{kafka_user}, %{kafka_group}) %{_localstatedir}/log/kafka
%{_sysusersdir}/kafka.conf


%post
%systemd_post kafka.service


%preun
%systemd_preun kafka.service


%postun
%systemd_postun_with_restart kafka.service


%clean
rm -rf %{buildroot}


%changelog
* Thu Dec 15 2026 "Brandon Dunne" <brandondunne@hotmail.com> - 4.4.0-1
- Update to v4.4.0

* Wed Dec 09 2026 "Adam Grare" <adam@grare.com> - 3.9.2-2
- Remove Kafka Connect and Jetty dependencies

* Tue Aug 04 2026 "Brandon Dunne" <brandondunne@hotmail.com> - 3.9.2-1
- Update to v3.9.2

* Fri May 29 2026 "Brandon Dunne" <brandondunne@hotmail.com> - 3.9.1-2
- Update service files to ensure that kafka and zookeeper log and data directories exist

* Thu Apr 2 2026 "Brandon Dunne" <brandondunne@hotmail.com> - 3.9.1-1
- Upgrade to v3.9.1
- Changes to support EL10 bootc
- Switch to sysuser config file for user and group creation

* Wed Feb 28 2024 "Brandon Dunne" <brandondunne@hotmail.com> - 3.7.0-1
- Upgrade to 3.7.0

* Thu Feb 22 2024 "Brandon Dunne" <brandondunne@hotmail.com> - 3.3.1-2
- Simplify permissions, both kafka and zookeeper need to read/write the same directories, share the same username & group

* Mon Oct 24 2022 "Brandon Dunne" <bdunne@redhat.com> - 3.3.1-1
- Upgrade to v3.3.1

* Fri Jul 08 2022 "Adam Grare" <adam@grare.com> - 3.2.0-1
- Upgrade to v3.2.0

* Wed Nov 11 2020 "Brandon Dunne" <bdunne@redhat.com> - 2.3.1-2
- Copy modified server.properties and zookeeper.properties config files to config-sample

* Wed Nov 20 2019 "Brandon Dunne" <bdunne@redhat.com> - 2.3.1-1
- Initial commit
